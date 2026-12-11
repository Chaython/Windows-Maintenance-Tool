#requires -Version 5.1
<#
.SYNOPSIS
    Registry backup regression tests for WMT.

.DESCRIPTION
    Exercises the production backup helpers from WMT-GUI.ps1 against synthetic
    HKCU keys. The tests never touch machine-wide registry data, but they do
    create and delete keys under HKCU\Software\WMT_BackupRegression_* and use
    reg.exe import to prove that every supported registry value kind survives a
    real delete/restore round-trip.
#>
[CmdletBinding()]
param(
    [string]$SourcePath
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($SourcePath)) {
    $SourcePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'WMT-GUI.ps1'
}

if ($PSVersionTable.PSEdition -ne 'Desktop' -or $PSVersionTable.PSVersion.Major -ne 5) {
    throw 'These registry backup regressions require Windows PowerShell 5.1 Desktop.'
}
if (-not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
    throw "WMT source file was not found: $SourcePath"
}

$source = [System.IO.File]::ReadAllText($SourcePath)
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput(
    $source,
    [ref]$tokens,
    [ref]$parseErrors
)
if ($parseErrors -and $parseErrors.Count -gt 0) {
    throw ("WMT-GUI.ps1 could not be parsed: " + (($parseErrors | ForEach-Object { $_.Message }) -join '; '))
}

function Get-ProductionFunctionText {
    param([string]$Name)
    $node = $ast.Find({
            param($candidate)
            $candidate -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $candidate.Name -eq $Name
        }, $true)
    if (-not $node) { throw "Missing production function: $Name" }
    return $node.Extent.Text
}

$requiredFunctions = @(
    'Convert-WmtRegistryPath',
    'Convert-WmtRegistryPathToRegExePath',
    'Get-WmtRegExeCandidatePaths',
    'ConvertTo-WmtComClassParentPath',
    'ConvertTo-WmtRegFileHexString',
    'Get-WmtRegFileStringBytes',
    'Get-WmtRegFileMultiStringBytes',
    'ConvertTo-WmtRegFileQuotedString',
    'ConvertTo-WmtRegFileValueName',
    'ConvertTo-WmtRegistryValueRegFileLine',
    'Get-WmtRegistryValueRegFileText',
    'Get-WmtRegistryKeyRegFileText',
    'Get-WmtRegistryKeyRegFileTextViaRegExe',
    'Backup-RegKey'
)
foreach ($name in $requiredFunctions) {
    Invoke-Expression (Get-ProductionFunctionText -Name $name)
}

$script:Assertions = 0
function Assert-True {
    param([bool]$Condition, [string]$Message)
    $script:Assertions++
    if (-not $Condition) { throw "Assertion failed: $Message" }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    $script:Assertions++
    if (-not [object]::Equals($Expected, $Actual)) {
        throw "Assertion failed: $Message (expected '$Expected', actual '$Actual')"
    }
}

function Test-ByteArraysEqual {
    param([byte[]]$Left, [byte[]]$Right)
    if ($null -eq $Left -or $null -eq $Right) { return ($null -eq $Left -and $null -eq $Right) }
    if ($Left.Length -ne $Right.Length) { return $false }
    for ($i = 0; $i -lt $Left.Length; $i++) {
        if ($Left[$i] -ne $Right[$i]) { return $false }
    }
    return $true
}

function Test-StringArraysEqual {
    param([string[]]$Left, [string[]]$Right)
    if ($null -eq $Left -or $null -eq $Right) { return ($null -eq $Left -and $null -eq $Right) }
    if ($Left.Length -ne $Right.Length) { return $false }
    for ($i = 0; $i -lt $Left.Length; $i++) {
        if (-not [string]::Equals([string]$Left[$i], [string]$Right[$i], [System.StringComparison]::Ordinal)) { return $false }
    }
    return $true
}

function Invoke-TestRegImport {
    param([string]$Path)
    $oldErrorActionPreference = $ErrorActionPreference
    try {
        # reg.exe writes its success message to stderr; PowerShell 5.1 turns
        # that into NativeCommandError when ErrorActionPreference is Stop.
        $ErrorActionPreference = 'Continue'
        & reg.exe import $Path 1>$null 2>$null | Out-Null
        return $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $oldErrorActionPreference
    }
}

function New-TestBackupFile {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("WMT_BackupRegression_{0}.reg" -f ([guid]::NewGuid().ToString('N')))
    Set-Content -LiteralPath $path -Value "Windows Registry Editor Version 5.00`r`n`r`n" -Encoding Unicode
    return $path
}

function Open-TestRegistryKey {
    param([string]$Path)
    $parts = Convert-WmtRegistryPath -Path $Path
    if (-not $parts) { throw "Test registry path could not be normalized: $Path" }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($parts.Hive, [Microsoft.Win32.RegistryView]::Default)
    try {
        $key = $base.OpenSubKey($parts.SubPath, $false)
        if (-not $key) { throw "Test registry key does not exist: $Path" }
        return $key
    }
    finally {
        $base.Close()
    }
}

function Write-TestRegistryValues {
    param([string]$SubPath)
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::CurrentUser, [Microsoft.Win32.RegistryView]::Default)
    try {
        $key = $base.CreateSubKey($SubPath)
        try {
            $key.SetValue('', 'default text', [Microsoft.Win32.RegistryValueKind]::String)
            $key.SetValue('SzValue', 'plain text', [Microsoft.Win32.RegistryValueKind]::String)
            $key.SetValue('ExpandValue', '%TEMP%\wmt-backup-test', [Microsoft.Win32.RegistryValueKind]::ExpandString)
            $key.SetValue('DwordValue', [int]-123456, [Microsoft.Win32.RegistryValueKind]::DWord)
            $key.SetValue('QwordValue', [long]81985529216486895, [Microsoft.Win32.RegistryValueKind]::QWord)
            $key.SetValue('BinaryValue', [byte[]](0, 1, 2, 127, 128, 255), [Microsoft.Win32.RegistryValueKind]::Binary)
            $key.SetValue('MultiValue', [string[]]@('first', 'second', 'third'), [Microsoft.Win32.RegistryValueKind]::MultiString)
            $key.SetValue('NoneValue', [byte[]](9, 8, 7, 6), [Microsoft.Win32.RegistryValueKind]::None)
            $key.SetValue('MultilineValue', "line1`r`nline2", [Microsoft.Win32.RegistryValueKind]::String)
            $key.SetValue("Tabbed`tName", "a`tb", [Microsoft.Win32.RegistryValueKind]::String)

            $nested = $key.CreateSubKey('Nested')
            try {
                $nested.SetValue('', 'nested default', [Microsoft.Win32.RegistryValueKind]::String)
                $nested.SetValue('NestedDword', [int]42, [Microsoft.Win32.RegistryValueKind]::DWord)
                $nested.SetValue('NestedBinary', [byte[]](4, 3, 2, 1), [Microsoft.Win32.RegistryValueKind]::Binary)
            }
            finally {
                $nested.Close()
            }

            # .reg section names survive bracketed key names; the native
            # serializer must not fall back or truncate them.
            foreach ($bracketName in @('Bracket]Child', 'Bracket[Child')) {
                $bracketKey = $key.CreateSubKey($bracketName)
                try {
                    $bracketKey.SetValue('', "default for $bracketName", [Microsoft.Win32.RegistryValueKind]::String)
                    $bracketKey.SetValue('BracketValue', $bracketName, [Microsoft.Win32.RegistryValueKind]::String)
                }
                finally {
                    $bracketKey.Close()
                }
            }
        }
        finally {
            $key.Close()
        }
    }
    finally {
        $base.Close()
    }
}

function Assert-TestRegistryValues {
    param([string]$Path)
    $key = Open-TestRegistryKey -Path $Path
    try {
        Assert-Equal 'default text' ([string]$key.GetValue('', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)) 'Default string value was not restored.'
        Assert-Equal ([Microsoft.Win32.RegistryValueKind]::String) $key.GetValueKind('') 'Default value kind was not preserved.'
        Assert-Equal 'plain text' ([string]$key.GetValue('SzValue')) 'REG_SZ value was not restored.'
        Assert-Equal ([Microsoft.Win32.RegistryValueKind]::String) $key.GetValueKind('SzValue') 'REG_SZ kind was not preserved.'
        Assert-Equal '%TEMP%\wmt-backup-test' ([string]$key.GetValue('ExpandValue', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)) 'REG_EXPAND_SZ value was expanded or lost.'
        Assert-Equal ([Microsoft.Win32.RegistryValueKind]::ExpandString) $key.GetValueKind('ExpandValue') 'REG_EXPAND_SZ kind was not preserved.'
        Assert-Equal ([int]-123456) ([int]$key.GetValue('DwordValue')) 'REG_DWORD value was not restored.'
        Assert-Equal ([Microsoft.Win32.RegistryValueKind]::DWord) $key.GetValueKind('DwordValue') 'REG_DWORD kind was not preserved.'
        Assert-Equal ([long]81985529216486895) ([long]$key.GetValue('QwordValue')) 'REG_QWORD value was not restored.'
        Assert-Equal ([Microsoft.Win32.RegistryValueKind]::QWord) $key.GetValueKind('QwordValue') 'REG_QWORD kind was not preserved.'
        Assert-True (Test-ByteArraysEqual ([byte[]](0, 1, 2, 127, 128, 255)) ([byte[]]$key.GetValue('BinaryValue'))) 'REG_BINARY bytes were not restored.'
        Assert-Equal ([Microsoft.Win32.RegistryValueKind]::Binary) $key.GetValueKind('BinaryValue') 'REG_BINARY kind was not preserved.'
        Assert-True (Test-StringArraysEqual ([string[]]@('first', 'second', 'third')) ([string[]]$key.GetValue('MultiValue'))) 'REG_MULTI_SZ strings were not restored.'
        Assert-Equal ([Microsoft.Win32.RegistryValueKind]::MultiString) $key.GetValueKind('MultiValue') 'REG_MULTI_SZ kind was not preserved.'
        Assert-True (Test-ByteArraysEqual ([byte[]](9, 8, 7, 6)) ([byte[]]$key.GetValue('NoneValue'))) 'REG_NONE bytes were not restored.'
        Assert-Equal ([Microsoft.Win32.RegistryValueKind]::None) $key.GetValueKind('NoneValue') 'REG_NONE kind was not preserved.'
        Assert-Equal "line1`r`nline2" ([string]$key.GetValue('MultilineValue')) 'A REG_SZ value containing newlines was not restored.'
        Assert-Equal ([Microsoft.Win32.RegistryValueKind]::String) $key.GetValueKind('MultilineValue') 'A newline-bearing REG_SZ changed type.'
        Assert-Equal "a`tb" ([string]$key.GetValue("Tabbed`tName")) 'A value name or data containing a tab was not restored.'
        Assert-Equal ([Microsoft.Win32.RegistryValueKind]::String) $key.GetValueKind("Tabbed`tName") 'A tab-bearing REG_SZ changed type.'

        $nested = $key.OpenSubKey('Nested', $false)
        if (-not $nested) { throw 'Assertion failed: nested registry subkey was not restored.' }
        try {
            Assert-Equal 'nested default' ([string]$nested.GetValue('')) 'Nested default value was not restored.'
            Assert-Equal ([int]42) ([int]$nested.GetValue('NestedDword')) 'Nested REG_DWORD value was not restored.'
            Assert-True (Test-ByteArraysEqual ([byte[]](4, 3, 2, 1)) ([byte[]]$nested.GetValue('NestedBinary'))) 'Nested REG_BINARY value was not restored.'
        }
        finally {
            $nested.Close()
        }

        foreach ($bracketName in @('Bracket]Child', 'Bracket[Child')) {
            $bracketKey = $key.OpenSubKey($bracketName, $false)
            if (-not $bracketKey) { throw "Assertion failed: bracketed key was not restored: $bracketName" }
            try {
                Assert-Equal "default for $bracketName" ([string]$bracketKey.GetValue('')) "Bracketed key default value was not restored: $bracketName"
                Assert-Equal $bracketName ([string]$bracketKey.GetValue('BracketValue')) "Bracketed key value was not restored: $bracketName"
            }
            finally {
                $bracketKey.Close()
            }
        }
    }
    finally {
        $key.Close()
    }
}

function Test-HivePathNormalization {
    $cases = @(
        [pscustomobject]@{ Path = 'HKEY_LOCAL_MACHINE\SOFTWARE\WMT\Test'; Root = 'HKLM'; Hive = [Microsoft.Win32.RegistryHive]::LocalMachine; SubPath = 'SOFTWARE\WMT\Test' },
        [pscustomobject]@{ Path = 'HKEY_CURRENT_USER\Software\WMT\Test'; Root = 'HKCU'; Hive = [Microsoft.Win32.RegistryHive]::CurrentUser; SubPath = 'Software\WMT\Test' },
        [pscustomobject]@{ Path = 'HKEY_CLASSES_ROOT\CLSID\{00000000-0000-0000-0000-000000000000}'; Root = 'HKCR'; Hive = [Microsoft.Win32.RegistryHive]::ClassesRoot; SubPath = 'CLSID\{00000000-0000-0000-0000-000000000000}' },
        [pscustomobject]@{ Path = 'HKEY_USERS\S-1-5-21-1-2-3-1001\Software\WMT'; Root = 'HKU'; Hive = [Microsoft.Win32.RegistryHive]::Users; SubPath = 'S-1-5-21-1-2-3-1001\Software\WMT' }
    )
    foreach ($case in $cases) {
        $parts = Convert-WmtRegistryPath -Path $case.Path
        Assert-True ($null -ne $parts) "HKEY_* path was not normalized: $($case.Path)"
        Assert-Equal $case.Root ([string]$parts.Root) "Unexpected root for $($case.Path)"
        Assert-Equal $case.Hive ([Microsoft.Win32.RegistryHive]$parts.Hive) "Unexpected hive for $($case.Path)"
        Assert-Equal $case.SubPath ([string]$parts.SubPath) "Unexpected subpath for $($case.Path)"
    }

    $registryScoped = Convert-WmtRegistryPath -Path 'Registry::HKEY_CURRENT_USER\Software\WMT'
    Assert-True ($null -ne $registryScoped) 'Registry::HKEY_CURRENT_USER was not normalized.'
    Assert-Equal 'Software\WMT' ([string]$registryScoped.SubPath) 'Registry::HKEY_CURRENT_USER subpath was not normalized.'

    Assert-Equal 'HKEY_CURRENT_USER\Software\WMT' (Convert-WmtRegistryPathToRegExePath -Path 'HKCU:\Software\WMT') 'HKCU: was not converted for reg.exe.'
    Assert-Equal 'HKEY_USERS\S-1-5-21-1-2-3-1001\Software\WMT' (Convert-WmtRegistryPathToRegExePath -Path 'HKU:\S-1-5-21-1-2-3-1001\Software\WMT') 'HKU: was not converted for reg.exe.'
    Assert-Equal 'HKEY_USERS\S-1-5-21-1-2-3-1001\Software\WMT' (Convert-WmtRegistryPathToRegExePath -Path 'HKEY_USERS\S-1-5-21-1-2-3-1001\Software\WMT') 'A full HKEY_USERS path was not retained for reg.exe.'
}

function Test-WorkerHelperInjection {
    $functionNamesMatch = [regex]::Match(
        $source,
        '\$functionNames\s*=\s*@\((?<Body>.*?)\)',
        [System.Text.RegularExpressions.RegexOptions]::Singleline
    )
    Assert-True $functionNamesMatch.Success 'The cleanup worker helper list could not be located.'
    $body = $functionNamesMatch.Groups['Body'].Value
    foreach ($name in @(
            'Get-WmtRegistryValueRegFileText',
            'Get-WmtRegistryKeyRegFileText',
            'Get-WmtRegistryKeyRegFileTextViaRegExe',
            'ConvertTo-WmtRegistryValueRegFileLine',
            'Backup-RegKey'
        )) {
        Assert-True ($body -match [regex]::Escape('"' + $name + '"')) "Cleanup worker helper list is missing $name."
    }

    Assert-True ($source -match [regex]::Escape('Backup failed; item not changed:')) 'The cleanup worker no longer fails closed when a backup fails.'
    Assert-True ($source -match [regex]::Escape('if ([string]::IsNullOrWhiteSpace($content)) { return $false }')) 'The consolidated backup appender no longer rejects empty content.'
    Assert-True ($source -match [regex]::Escape('Already absent (no change):')) 'The cleanup worker no longer reports already-absent targets separately.'
}

function Get-CleanupWorkerFunctionNames {
    $match = [regex]::Match(
        $source,
        '\$functionNames\s*=\s*@\((?<Body>.*?)\)',
        [System.Text.RegularExpressions.RegexOptions]::Singleline
    )
    if (-not $match.Success) { throw 'The cleanup worker helper list could not be located.' }
    $names = @(
        [regex]::Matches($match.Groups['Body'].Value, '"([^"]+)"') |
        ForEach-Object { $_.Groups[1].Value }
    )
    if ($names.Count -eq 0) { throw 'The cleanup worker helper list was empty.' }
    return $names
}

function Get-CleanupWorkerScriptBlock {
    $node = $ast.Find({
            param($candidate)
            $candidate -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -and
            $candidate.Extent.Text -match 'Registry cleanup started in background\. Selected items:'
        }, $true)
    if (-not $node) { throw 'The production cleanup worker scriptblock could not be located.' }
    $blockText = $node.Extent.Text.Trim()
    if (-not $blockText.StartsWith('{') -or -not $blockText.EndsWith('}')) {
        throw 'The production cleanup worker scriptblock text was not a braced block.'
    }
    return [scriptblock]::Create($blockText.Substring(1, $blockText.Length - 2))
}

function New-TestCleanupItem {
    param(
        [string]$RegPath,
        [string]$ValueName = $null,
        [string]$Type = 'Value'
    )
    return [pscustomobject]@{
        Problem    = 'Registry backup regression item'
        Action     = 'Delete'
        Type       = $Type
        DisplayKey = $RegPath
        RegPath    = $RegPath
        ValueName  = $ValueName
        Data       = ''
        WhyFlagged = 'Synthetic test fixture'
    }
}

function Invoke-TestCleanupWorker {
    param([object[]]$Items)
    $backupDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ("WMT_WorkerRegression_{0}" -f ([guid]::NewGuid().ToString('N')))
    New-Item -ItemType Directory -Path $backupDirectory -Force | Out-Null

    $sync = [hashtable]::Synchronized(@{
            Logs        = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
            Status      = 'Starting registry cleanup...'
            Progress    = 0
            IsCompleted = $false
            Error       = $null
            Result      = $null
        })

    $CleanupSync = $sync
    $CleanupItems = @($Items)
    $CleanupBackupDirectory = $backupDirectory
    $CleanupRestorePoint = $false

    $worker = Get-CleanupWorkerScriptBlock
    & $worker

    if ($sync.Error) { throw "The production cleanup worker failed: $($sync.Error)" }
    return [pscustomobject]@{
        Sync      = $sync
        Directory = $backupDirectory
        Result    = $sync.Result
        LogText   = (@($sync.Logs) -join [Environment]::NewLine)
    }
}

function Invoke-TestCleanupWorkerInRunspace {
    param([object[]]$Items)
    $backupDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ("WMT_WorkerRunspace_{0}" -f ([guid]::NewGuid().ToString('N')))
    New-Item -ItemType Directory -Path $backupDirectory -Force | Out-Null

    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($name in @(Get-CleanupWorkerFunctionNames)) {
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
        $runspace.SessionStateProxy.SetVariable('CleanupBackupDirectory', $backupDirectory)
        $runspace.SessionStateProxy.SetVariable('CleanupRestorePoint', $false)

        $ps = [PowerShell]::Create()
        $ps.Runspace = $runspace
        [void]$ps.AddScript((Get-CleanupWorkerScriptBlock).ToString())
        [void]$ps.Invoke()
    }
    finally {
        if ($ps) { $ps.Dispose() }
        try { $runspace.Close() } catch {}
        try { $runspace.Dispose() } catch {}
    }

    if ($sync.Error) { throw "The runspace cleanup worker failed: $($sync.Error)" }
    return [pscustomobject]@{
        Sync      = $sync
        Directory = $backupDirectory
        Result    = $sync.Result
        LogText   = (@($sync.Logs) -join [Environment]::NewLine)
    }
}

$rootSuffix = [guid]::NewGuid().ToString('N')
$subPath = "Software\WMT_BackupRegression_$rootSuffix"
$testRoot = "HKCU:\$subPath"
$unsafeRoot = "HKCU:\Software\WMT_UnsafeName_$rootSuffix"
$workerBase = "HKCU:\Software\WMT_WorkerRegression_$rootSuffix"
$backupFiles = [System.Collections.Generic.List[string]]::new()
$workerBackupDirectories = [System.Collections.Generic.List[string]]::new()

try {
    Test-HivePathNormalization
    Test-WorkerHelperInjection

    Write-TestRegistryValues -SubPath $subPath

    # Full-key backup: every supported value kind plus a nested subkey must be
    # serialized natively and survive a real delete + reg.exe import round-trip.
    $keyBackup = New-TestBackupFile
    [void]$backupFiles.Add($keyBackup)
    $keyItem = [pscustomobject]@{
        RegPath   = $testRoot
        ValueName = ''
        Type      = 'Key'
    }
    $keyResult = Backup-RegKey -ItemObj $keyItem -FilePath $keyBackup
    Assert-True ([bool]$keyResult.Success) "Key backup failed: $($keyResult.Detail)"
    Assert-True ([bool]$keyResult.Written) 'Key backup did not report a written backup.'
    Assert-True ([bool]$keyResult.Missing -eq $false) 'An existing key was reported missing.'
    Assert-True ([string]::IsNullOrWhiteSpace([string]$keyResult.Detail)) "Key backup unexpectedly used a fallback: $($keyResult.Detail)"

    $keyContent = Get-Content -LiteralPath $keyBackup -Raw -Encoding Unicode
    foreach ($expected in @(
            ('[HKEY_CURRENT_USER\' + $subPath + ']'),
            '@="default text"',
            '"SzValue"="plain text"',
            '"ExpandValue"=hex(2):',
            '"DwordValue"=dword:',
            '"QwordValue"=hex(b):',
            '"BinaryValue"=hex:',
            '"MultiValue"=hex(7):',
            '"NoneValue"=hex(0):',
            '"MultilineValue"=hex(1):',
            ('"Tabbed' + "`t" + 'Name"="a' + "`t" + 'b"'),
            '\Nested]',
            '"NestedDword"=dword:',
            '\Bracket]Child]',
            '\Bracket[Child]'
        )) {
        Assert-True ($keyContent.IndexOf($expected, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) "Key backup is missing: $expected"
    }

    Remove-Item -LiteralPath $testRoot -Recurse -Force
    Assert-Equal 0 (Invoke-TestRegImport -Path $keyBackup) 'reg.exe could not import the full-key backup.'
    Assert-TestRegistryValues -Path $testRoot

    # Value backup: only the selected value is serialized, and its exact type
    # must survive deletion and restore.
    $valueBackup = New-TestBackupFile
    [void]$backupFiles.Add($valueBackup)
    $valueItem = [pscustomobject]@{
        RegPath   = $testRoot
        ValueName = 'QwordValue'
        Type      = 'Value'
    }
    $valueResult = Backup-RegKey -ItemObj $valueItem -FilePath $valueBackup
    Assert-True ([bool]$valueResult.Success) "Value backup failed: $($valueResult.Detail)"
    Assert-True ([bool]$valueResult.Written) 'Value backup did not report a written backup.'
    $valueContent = Get-Content -LiteralPath $valueBackup -Raw -Encoding Unicode
    Assert-True ($valueContent -match '"QwordValue"=hex\(b\):') 'Value backup did not serialize REG_QWORD with hex(b).'
    Assert-True ($valueContent -notmatch '"SzValue"=') 'Value backup included unrelated values from the same key.'

    Remove-ItemProperty -LiteralPath $testRoot -Name 'QwordValue' -Force
    Assert-Equal 0 (Invoke-TestRegImport -Path $valueBackup) 'reg.exe could not import the value backup.'
    $restored = Open-TestRegistryKey -Path $testRoot
    try {
        Assert-Equal ([long]81985529216486895) ([long]$restored.GetValue('QwordValue')) 'The backed-up REG_QWORD value was not restored.'
        Assert-Equal ([Microsoft.Win32.RegistryValueKind]::QWord) $restored.GetValueKind('QwordValue') 'The restored value changed type.'
        Assert-Equal 'plain text' ([string]$restored.GetValue('SzValue')) 'Deleting one value damaged an unrelated value.'
    }
    finally {
        $restored.Close()
    }

    # The default value is addressed as (Default) by cleanup items.
    $defaultBackup = New-TestBackupFile
    [void]$backupFiles.Add($defaultBackup)
    $defaultItem = [pscustomobject]@{
        RegPath   = $testRoot
        ValueName = '(Default)'
        Type      = 'Value'
    }
    $defaultResult = Backup-RegKey -ItemObj $defaultItem -FilePath $defaultBackup
    Assert-True ([bool]$defaultResult.Success) "Default-value backup failed: $($defaultResult.Detail)"
    $defaultContent = Get-Content -LiteralPath $defaultBackup -Raw -Encoding Unicode
    Assert-True ($defaultContent -match '(?m)^@="default text"') 'The default value was not serialized as @=.'
    $deleteKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::CurrentUser, [Microsoft.Win32.RegistryView]::Default)
    try {
        $deleteSubKey = $deleteKey.OpenSubKey($subPath, $true)
        try {
            $deleteSubKey.DeleteValue('', $false)
        }
        finally {
            $deleteSubKey.Close()
        }
    }
    finally {
        $deleteKey.Close()
    }
    Assert-Equal 0 (Invoke-TestRegImport -Path $defaultBackup) 'reg.exe could not import the default-value backup.'
    $restored = Open-TestRegistryKey -Path $testRoot
    try {
        Assert-Equal 'default text' ([string]$restored.GetValue('')) 'The default value was not restored.'
    }
    finally {
        $restored.Close()
    }

    # SetPendingRename previously had no backup branch at all. It must now back
    # up the entire REG_MULTI_SZ value before the worker rewrites it.
    $pendingName = 'PendingFileRenameOperations'
    $pendingValues = [string[]]@('\??\C:\Temp\wmt-a', '\??\C:\Temp\wmt-b')
    $writeKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::CurrentUser, [Microsoft.Win32.RegistryView]::Default)
    try {
        $pendingKey = $writeKey.OpenSubKey($subPath, $true)
        try {
            $pendingKey.SetValue($pendingName, $pendingValues, [Microsoft.Win32.RegistryValueKind]::MultiString)
        }
        finally {
            $pendingKey.Close()
        }
    }
    finally {
        $writeKey.Close()
    }

    $pendingBackup = New-TestBackupFile
    [void]$backupFiles.Add($pendingBackup)
    $pendingItem = [pscustomobject]@{
        RegPath   = $testRoot
        ValueName = $pendingName
        Type      = 'SetPendingRename'
        NewData   = [string[]]@('\??\C:\Temp\wmt-a')
    }
    $pendingResult = Backup-RegKey -ItemObj $pendingItem -FilePath $pendingBackup
    Assert-True ([bool]$pendingResult.Success) "SetPendingRename backup failed: $($pendingResult.Detail)"
    Assert-True ([bool]$pendingResult.Written) 'SetPendingRename backup did not report a written backup.'
    $pendingContent = Get-Content -LiteralPath $pendingBackup -Raw -Encoding Unicode
    Assert-True ($pendingContent -match '"PendingFileRenameOperations"=hex\(7\):') 'SetPendingRename was not backed up as REG_MULTI_SZ.'
    Remove-ItemProperty -LiteralPath $testRoot -Name $pendingName -Force
    Assert-Equal 0 (Invoke-TestRegImport -Path $pendingBackup) 'reg.exe could not import the SetPendingRename backup.'
    $restored = Open-TestRegistryKey -Path $testRoot
    try {
        Assert-Equal ([Microsoft.Win32.RegistryValueKind]::MultiString) $restored.GetValueKind($pendingName) 'The SetPendingRename backup changed the value type.'
        Assert-True (Test-StringArraysEqual $pendingValues ([string[]]$restored.GetValue($pendingName))) 'The SetPendingRename backup did not restore every pair.'
    }
    finally {
        $restored.Close()
    }

    # Missing targets are reported as Missing (no backup section) rather than
    # producing an empty [section] that would restore nothing.
    $missingKeyItem = [pscustomobject]@{
        RegPath   = "HKCU:\Software\WMT_BackupRegression_Missing_$rootSuffix"
        ValueName = ''
        Type      = 'Key'
    }
    $missingKeyFile = New-TestBackupFile
    [void]$backupFiles.Add($missingKeyFile)
    $missingKeyResult = Backup-RegKey -ItemObj $missingKeyItem -FilePath $missingKeyFile
    Assert-True ([bool]$missingKeyResult.Success -and [bool]$missingKeyResult.Missing) 'A missing key was not reported as missing.'
    Assert-True (-not [bool]$missingKeyResult.Written) 'A missing key wrote a backup section.'
    $missingSections = @((Get-Content -LiteralPath $missingKeyFile -Raw -Encoding Unicode) -split '\[HKEY_' | Select-Object -Skip 1)
    Assert-Equal 0 $missingSections.Count 'A missing key produced a registry section.'

    $missingValueItem = [pscustomobject]@{
        RegPath   = $testRoot
        ValueName = 'DefinitelyMissingValue'
        Type      = 'SetPendingRename'
    }
    $missingValueFile = New-TestBackupFile
    [void]$backupFiles.Add($missingValueFile)
    $missingValueResult = Backup-RegKey -ItemObj $missingValueItem -FilePath $missingValueFile
    Assert-True ([bool]$missingValueResult.Success -and [bool]$missingValueResult.Missing) 'A missing SetPendingRename value was not reported as missing.'
    Assert-True (-not [bool]$missingValueResult.Written) 'A missing value wrote a backup section.'

    # A serializer/reg.exe failure must return Success=$false. The cleanup
    # worker treats that as a hard stop for the item.
    $badItem = [pscustomobject]@{
        RegPath   = 'NotARegistryPath'
        ValueName = ''
        Type      = 'Key'
    }
    $badFile = New-TestBackupFile
    [void]$backupFiles.Add($badFile)
    $badLength = (Get-Item -LiteralPath $badFile).Length
    $badResult = Backup-RegKey -ItemObj $badItem -FilePath $badFile
    Assert-True (-not [bool]$badResult.Success) 'An unbackupable registry path reported success.'
    Assert-True (-not [bool]$badResult.Written) 'An unbackupable registry path reported a written backup.'
    Assert-Equal $badLength (Get-Item -LiteralPath $badFile).Length 'An unbackupable registry path appended content to the backup file.'

    # reg.exe cannot round-trip newline-bearing key or value names. The native
    # serializer must report those as unsafe and the backup helper must not
    # trust a reg.exe fallback that would silently restore nothing.
    $unsafeSubPath = "Software\WMT_UnsafeName_$rootSuffix"
    $unsafeBase = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::CurrentUser, [Microsoft.Win32.RegistryView]::Default)
    try {
        $unsafeKey = $unsafeBase.CreateSubKey("$unsafeSubPath\Bad`nChild")
        if ($unsafeKey) { $unsafeKey.Close() }
        $unsafeKey = $unsafeBase.OpenSubKey($unsafeSubPath, $true)
        try {
            $unsafeKey.SetValue("Bad`nValue", 'unsafe', [Microsoft.Win32.RegistryValueKind]::String)
        }
        finally {
            $unsafeKey.Close()
        }
    }
    finally {
        $unsafeBase.Close()
    }

    $unsafeKeyFile = New-TestBackupFile
    [void]$backupFiles.Add($unsafeKeyFile)
    $unsafeKeyLength = (Get-Item -LiteralPath $unsafeKeyFile).Length
    $unsafeKeyResult = Backup-RegKey -ItemObj ([pscustomobject]@{
            RegPath   = $unsafeRoot
            ValueName = ''
            Type      = 'Key'
        }) -FilePath $unsafeKeyFile
    Assert-True (-not [bool]$unsafeKeyResult.Success) 'A newline-bearing child key name was backed up by the unsafe fallback.'
    Assert-True (-not [bool]$unsafeKeyResult.Written) 'A newline-bearing child key name produced a written backup.'
    Assert-True (([string]$unsafeKeyResult.Detail) -match 'cannot represent') 'The unsafe key-name failure did not explain the representation limit.'
    Assert-Equal $unsafeKeyLength (Get-Item -LiteralPath $unsafeKeyFile).Length 'An unsafe child key name appended fallback content.'

    $unsafeValueFile = New-TestBackupFile
    [void]$backupFiles.Add($unsafeValueFile)
    $unsafeValueLength = (Get-Item -LiteralPath $unsafeValueFile).Length
    $unsafeValueResult = Backup-RegKey -ItemObj ([pscustomobject]@{
            RegPath   = $unsafeRoot
            ValueName = "Bad`nValue"
            Type      = 'Value'
        }) -FilePath $unsafeValueFile
    Assert-True (-not [bool]$unsafeValueResult.Success) 'A newline-bearing value name was backed up by the unsafe fallback.'
    Assert-True (-not [bool]$unsafeValueResult.Written) 'A newline-bearing value name produced a written backup.'
    Assert-True (([string]$unsafeValueResult.Detail) -match 'cannot represent') 'The unsafe value-name failure did not explain the representation limit.'
    Assert-Equal $unsafeValueLength (Get-Item -LiteralPath $unsafeValueFile).Length 'An unsafe value name appended fallback content.'

    # End-to-end worker test: run the exact scriptblock and helper set injected
    # by Start-WmtRegistryCleanupBackground. A successful item must be removed
    # and appended to the consolidated backup; an already-absent item must be
    # skipped, not counted as fixed.
    foreach ($name in @(Get-CleanupWorkerFunctionNames)) {
        if (-not (Get-Command -Name $name -CommandType Function -ErrorAction SilentlyContinue)) {
            Invoke-Expression (Get-ProductionFunctionText -Name $name)
        }
    }

    $goodRoot = Join-Path $workerBase 'Good'
    $absentRoot = Join-Path $workerBase 'Absent'
    New-Item -Path $goodRoot -Force | Out-Null
    Set-ItemProperty -LiteralPath $goodRoot -Name 'RemoveMe' -Value 'remove me'

    $workerOutcome = Invoke-TestCleanupWorker -Items @(
        (New-TestCleanupItem -RegPath $goodRoot -ValueName 'RemoveMe' -Type 'Value')
        (New-TestCleanupItem -RegPath $absentRoot -Type 'Key')
    )
    [void]$workerBackupDirectories.Add($workerOutcome.Directory)
    Assert-Equal 1 ([int]$workerOutcome.Result.Fixed) 'The worker did not count exactly one successful change.'
    Assert-Equal 1 ([int]$workerOutcome.Result.Skipped) 'The worker did not count the already-absent item as skipped.'
    Assert-Equal 1 ([int]$workerOutcome.Result.BackupCount) 'The worker did not append exactly one verified item backup.'
    Assert-True (Test-Path -LiteralPath ([string]$workerOutcome.Result.BackupFile) -PathType Leaf) 'The worker did not create a consolidated backup.'
    $workerBackupText = Get-Content -LiteralPath ([string]$workerOutcome.Result.BackupFile) -Raw -Encoding Unicode
    Assert-True ($workerBackupText -match '^Windows Registry Editor Version 5\.00') 'The consolidated backup is missing its .reg header.'
    Assert-True ($workerBackupText -match '"RemoveMe"=') 'The consolidated backup is missing the removed value.'
    Assert-True ($null -eq (Get-ItemProperty -LiteralPath $goodRoot -Name 'RemoveMe' -ErrorAction SilentlyContinue)) 'The worker did not remove the selected value.'
    Assert-True ($workerOutcome.LogText -match 'Already absent \(no change\):') 'The worker did not log the already-absent item separately.'

    # Run the worker again through a dedicated runspace with the exact
    # InitialSessionState function entries production uses. This proves the
    # helper injection list is complete across the runspace boundary.
    $runspaceRoot = Join-Path $workerBase 'Runspace'
    $runspaceAbsentRoot = Join-Path $workerBase 'RunspaceAbsent'
    New-Item -Path $runspaceRoot -Force | Out-Null
    Set-ItemProperty -LiteralPath $runspaceRoot -Name 'RemoveViaRunspace' -Value 'runspace value'
    $runspaceOutcome = Invoke-TestCleanupWorkerInRunspace -Items @(
        (New-TestCleanupItem -RegPath $runspaceRoot -ValueName 'RemoveViaRunspace' -Type 'Value')
        (New-TestCleanupItem -RegPath $runspaceAbsentRoot -Type 'Key')
    )
    [void]$workerBackupDirectories.Add($runspaceOutcome.Directory)
    Assert-Equal 1 ([int]$runspaceOutcome.Result.Fixed) 'The runspace worker did not change exactly one selected value.'
    Assert-Equal 1 ([int]$runspaceOutcome.Result.Skipped) 'The runspace worker did not skip the already-absent key.'
    Assert-Equal 1 ([int]$runspaceOutcome.Result.BackupCount) 'The runspace worker did not append exactly one verified backup.'
    Assert-True ($null -eq (Get-ItemProperty -LiteralPath $runspaceRoot -Name 'RemoveViaRunspace' -ErrorAction SilentlyContinue)) 'The runspace worker did not remove the selected value.'
    $runspaceBackupText = Get-Content -LiteralPath ([string]$runspaceOutcome.Result.BackupFile) -Raw -Encoding Unicode
    Assert-True ($runspaceBackupText -match '"RemoveViaRunspace"=') 'The runspace backup is missing the removed value.'
    Assert-True ($runspaceOutcome.LogText -match 'Already absent \(no change\):') 'The runspace worker did not report the already-absent item.'

    # A failed backup must block the first change, but must not poison the
    # dedupe set: the duplicate item has to take a fresh backup and succeed.
    function Invoke-TestWorkerRetryScenario {
        param([string]$RetryRoot)
        $originalBackup = (Get-Command -Name Backup-RegKey -CommandType Function -ErrorAction Stop).ScriptBlock
        $script:RetryBackupAttempts = 0
        function Backup-RegKey {
            param($ItemObj, $FilePath)
            if ([string]$ItemObj.ValueName -eq 'RetryDeleteMe') {
                $script:RetryBackupAttempts++
                if ($script:RetryBackupAttempts -eq 1) {
                    return [pscustomobject]@{ Success = $false; Written = $false; Missing = $false; Detail = 'forced first-attempt backup failure' }
                }
            }
            & $originalBackup -ItemObj $ItemObj -FilePath $FilePath
        }

        New-Item -Path $RetryRoot -Force | Out-Null
        Set-ItemProperty -LiteralPath $RetryRoot -Name 'RetryDeleteMe' -Value 'retry me'
        $items = @(
            (New-TestCleanupItem -RegPath $RetryRoot -ValueName 'RetryDeleteMe' -Type 'Value')
            (New-TestCleanupItem -RegPath $RetryRoot -ValueName 'RetryDeleteMe' -Type 'Value')
        )
        $outcome = Invoke-TestCleanupWorker -Items $items
        return [pscustomobject]@{
            Outcome  = $outcome
            Attempts = [int]$script:RetryBackupAttempts
        }
    }

    $retryRoot = Join-Path $workerBase 'Retry'
    $retryScenario = Invoke-TestWorkerRetryScenario -RetryRoot $retryRoot
    [void]$workerBackupDirectories.Add($retryScenario.Outcome.Directory)
    Assert-Equal 2 $retryScenario.Attempts 'The duplicate item did not retry the backup after the first attempt failed.'
    Assert-Equal 1 ([int]$retryScenario.Outcome.Result.Fixed) 'The retried item was not changed exactly once.'
    Assert-Equal 1 ([int]$retryScenario.Outcome.Result.Skipped) 'The blocked first item was not counted as skipped.'
    Assert-Equal 1 ([int]$retryScenario.Outcome.Result.BackupCount) 'The retried item did not produce exactly one verified backup.'
    Assert-True ($retryScenario.Outcome.LogText -match 'Backup failed; item not changed:') 'The worker did not log the blocked backup.'
    Assert-True ($null -eq (Get-ItemProperty -LiteralPath $retryRoot -Name 'RetryDeleteMe' -ErrorAction SilentlyContinue)) 'The retried value was not removed.'
    $retryBackupText = Get-Content -LiteralPath ([string]$retryScenario.Outcome.Result.BackupFile) -Raw -Encoding Unicode
    Assert-True ($retryBackupText -match '"RetryDeleteMe"=') 'The retry backup is missing the removed value.'

    Write-Host ("PASS: {0} registry backup assertions." -f $script:Assertions)
    Write-Host 'All registry backup regressions passed.'
}
finally {
    try { Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue } catch {}
    try { Remove-Item -LiteralPath $unsafeRoot -Recurse -Force -ErrorAction SilentlyContinue } catch {}
    try { Remove-Item -LiteralPath $workerBase -Recurse -Force -ErrorAction SilentlyContinue } catch {}
    foreach ($file in $backupFiles) {
        if (Test-Path -LiteralPath $file -PathType Leaf) {
            Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
        }
    }
    foreach ($directory in $workerBackupDirectories) {
        if (Test-Path -LiteralPath $directory -PathType Container) {
            Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# Every assertion passed. Report success explicitly: best-effort cleanup above
# can leave $? false when a suppressed Remove-Item fails, which otherwise makes
# a CI wrapper that invokes this script exit with code 1. An assertion failure
# throws before this point, so real failures still surface.
if ($MyInvocation.InvocationName -ne '.') { exit 0 }
