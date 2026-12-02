# Microsoft Store MSIX packaging

This folder builds Windows Maintenance Tool as a full-trust MSIX package with
`MakeAppx.exe`. The package is designed for Microsoft Partner Center / Store
certification: it launches at medium integrity, never requests UAC elevation,
does not self-update, and keeps all writable state in the user's LocalAppData.

The portable GitHub release is unchanged and still embeds an administrator
manifest (`PS2EXE\Build-Exe.ps1 -RequireAdmin`).

## What changed for the Store build

| Area | Portable build | MSIX / Store build |
| --- | --- | --- |
| Launch elevation | `requireAdministrator` manifest | `asInvoker`, medium integrity |
| Automatic UAC restart | Yes | Removed |
| Manual elevation | Support/tray "Restart as Administrator" | Not offered |
| Data location | `data\` beside the EXE | `%LOCALAPPDATA%\WindowsMaintenanceTool\data` (packaged apps redirect this to `%LOCALAPPDATA%\Packages\<PackageFamilyName>\LocalCache\Local\WindowsMaintenanceTool\data`) |
| Self-update | GitHub/WinGet updater | Disabled; Microsoft Store services the app |
| Start with Windows | Elevated scheduled task | Disabled in packaged mode |
| Take Ownership shell menu | HKCR registration | Disabled in packaged mode |
| System Restore / HKLM export | Available when elevated | Blocked with an explanation |
| Taskbar AppUserModelID | Explicit WMT ID | Package identity (system-assigned) |

Admin-only actions are checked at runtime, not only hidden in the UI, so a
button reached through search or automation still shows a clear permission
message instead of failing halfway through.

## Prerequisites

- Windows 10 version 1809 (build 17763) or newer, x64.
- Windows PowerShell 5.1.
- PS2EXE 1.0.18 (the build script installs it with `-InstallPS2EXE`).
- `MakeAppx.exe` and `signtool.exe`:
  - from the Windows SDK, or
  - downloaded automatically with `-InstallBuildTools` (NuGet
    `Microsoft.Windows.SDK.BuildTools`), or
  - passed explicitly with `-MakeAppxPath` / `-SigntoolPath`.

## Build

From the repository root:

```powershell
# First run: downloads MakeAppx/signtool and installs PS2EXE if needed.
.\MSIX\Build-Msix.ps1 -InstallBuildTools -InstallPS2EXE
```

The output is:

```text
dist\msix\WindowsMaintenanceTool_<version>_x64.msix
```

To use an already-built portable EXE (the script still rejects an embedded
`requireAdministrator` manifest):

```powershell
.\MSIX\Build-Msix.ps1 -SkipExeBuild -InstallBuildTools
```

To sign in the same step:

```powershell
.\MSIX\Build-Msix.ps1 -InstallBuildTools `
  -Sign `
  -CertificatePath .\wmt-test.pfx `
  -CertificatePassword "<password>"
```

## Partner Center identity

Before submitting, replace the placeholder identity with the values from
**Partner Center > Product management > Product identity**:

```powershell
.\MSIX\Build-Msix.ps1 -InstallBuildTools `
  -PackageName "12345Publisher.WindowsMaintenanceTool" `
  -Publisher "CN=12345678-1234-1234-1234-123456789012" `
  -PublisherDisplayName "Chaython"
```

The manifest template lives in `MSIX\AppxManifest.xml`. You can also edit the
`<Identity>` element directly. `Name` and `Publisher` **must** match Partner
Center exactly or the submission is rejected.

The package version is read from `$AppVersion` in `WMT-GUI.ps1` and converted
to a four-part MSIX version (for example `1.2.3` becomes `1.2.3.0`). Increment
`$AppVersion` for every Store submission.

## Local install and test

```powershell
.\MSIX\Install-Msix.ps1
```

For an unsigned package, this script:

1. creates or reuses a self-signed code-signing certificate whose subject
   matches the package publisher,
2. signs the `.msix` with `signtool`,
3. exports the public certificate as
   `dist\msix\wmt-test-signing.cer`,
4. trusts the certificate in `CurrentUser\TrustedPeople`,
5. installs with `Add-AppxPackage`, and
6. launches the app through `shell:AppsFolder`.

Windows requires the signing certificate in `LocalMachine\TrustedPeople` and
trusted-app sideloading enabled. If the first install reports `0x800B0109` or
`0x80073CFF`, run the one-time setup from an elevated PowerShell:

```powershell
.\MSIX\Enable-LocalTest.ps1 -CertificatePath .\dist\msix\wmt-test-signing.cer
```

Then rerun `.\MSIX\Install-Msix.ps1`. This is development-only setup; Store
installs already have a Microsoft-trusted signature and sideloading policy.

Remove the test install with:

```powershell
.\MSIX\Install-Msix.ps1 -Uninstall
```

## Store submission checklist

1. Reserve the app name in Partner Center and copy the assigned **Package/Identity/Name**,
   **Publisher**, and **Publisher display name**.
2. Update `MSIX\AppxManifest.xml` (or pass the three build parameters) with those values.
3. Increment `$AppVersion` in `WMT-GUI.ps1`.
4. Build with `.\MSIX\Build-Msix.ps1 -InstallBuildTools`.
5. Test the exact package with `.\MSIX\Install-Msix.ps1` and confirm:
   - no UAC prompt at launch,
   - the app starts for a standard user,
   - settings persist under the packaged LocalAppData path
     (`%LOCALAPPDATA%\Packages\<PackageFamilyName>\LocalCache\Local\WindowsMaintenanceTool\data`),
   - admin-only actions show the Store-edition message.
6. Upload the `.msix` in Partner Center.
7. Complete the **restricted capability** justification for `runFullTrust`
   (required for packaged desktop apps) and the privacy policy URL.
8. Run the Windows App Certification Kit locally if available and confirm the
   UAC test passes.

Microsoft signs Store packages; do not submit a self-signed package for
public distribution. The self-signed path is only for local testing.

## Store compliance notes

- **No elevation at launch.** The payload EXE is built without PS2EXE's
  `-RequireAdmin`, so it embeds no administrator manifest and Windows treats
  it as `asInvoker`. `Build-Msix.ps1` checks the compiled EXE and fails the
  build if `requireAdministrator` or `highestAvailable` is present.
- **No elevation at runtime.** Packaged builds never call
  `Start-Process -Verb RunAs`. The startup self-elevation block was removed
  and the manual restart helper refuses to run in packaged mode.
- **No self-update.** `Start-UpdateCheckBackground` returns immediately in
  packaged mode; Store updates come from the Store.
- **Writable state is user-scoped.** `Get-DataPath` redirects to LocalAppData
  before the first data access, so settings, caches, logs, backups, and
  downloaded cleaner definitions never touch the read-only package image.
- **No elevated startup task.** The Start with Windows feature uses
  `RunLevel=Highest`; it is disabled in packaged mode.
- **No machine-wide shell extensions.** The Take Ownership context menu
  writes to HKCR and is disabled in packaged mode.
- **WinGet stays available.** Per-user WinGet operations work without
  elevation. WMT's own WinGet row is skipped in packaged mode so it cannot try
  to replace the MSIX image.

## Troubleshooting

**`MakeAppx.exe was not found`**
Install the Windows SDK or rerun with `-InstallBuildTools`.

**`Add-AppxPackage : Deployment failed ... 0x800B0109`**
The signing certificate is not trusted in `LocalMachine\TrustedPeople`. From
an elevated PowerShell, run:

```powershell
.\MSIX\Enable-LocalTest.ps1 -CertificatePath .\dist\msix\wmt-test-signing.cer
```

**`Deployment failed ... 0x80073CFF` / sideloading disabled**
The same elevated `Enable-LocalTest.ps1` call enables trusted-app sideloading.
You can also enable it manually under
`Settings > System > For developers > Sideload apps`.

**The app starts elevated anyway**
Rebuild without `-SkipExeBuild`, or delete
`dist\msix\payload\WindowsMaintenanceTool.exe` and rebuild. The build script
rejects an EXE containing `requireAdministrator`, but a stale package may
still be installed; remove it with `Install-Msix.ps1 -Uninstall` first.
