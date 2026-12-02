# Microsoft Store MSIX packaging

## Store edition feature availability

> **Read this first:** the Store package is a **safe, standard-user edition**,
> not a drop-in replacement for the portable build. The repair features that
> make WMT useful on an administrator account cannot run inside an MSIX package
> without violating Store policy.

| Page | Store MSIX | Portable build |
| --- | --- | --- |
| Updates | WinGet installs and updates user-scope packages; machine-scope installers may still fail | Full WinGet behavior |
| Tweaks | Per-user (HKCU) tweaks, Explorer/UI changes, per-user context-menu entries | Also HKLM policies, services, pagefile, hibernation, HAGS, memory compression |
| System Health | Explanation banner; SFC, DISM, CHKDSK, and Quick Fix are disabled | Full repair tools |
| Network & DNS | IP config, route save/view, hosts backup, read-only diagnostics | DNS/DoH changes, flush, Wi-Fi reset, hosts editing, full repair |
| Firewall | Search, reload, and read-only rule details | Add/edit/delete/export/import/reset |
| Drivers | Search, reload, report, and read-only details | Install/remove/export/clean/toggle devices |
| Cleanup | Temp files, shortcut repair, Xbox data, free-space report | Registry cleaner, Disk Cleanup, admin cleanup |
| My Device | Hardware/OS information and safe shortcuts | Admin shortcuts (Disk Management, Diskpart, restore) |
| Utilities | System report, compact compression, per-user Startup Manager, read-only Task Scheduler, per-user context menu, GPU reset, disk usage, .NET SDK roll-forward | WinRE, restore points, services, Windows Update repair, Gpedit, SSD trim, machine .NET policy |
| Support | Settings, logs, links | Start with Windows, elevation helper |

**Why the gap exists:** an MSIX full-trust app still runs at medium integrity.
It cannot write HKLM/HKCR, change services, install drivers, reset the network
stack, or run DISM/SFC against the online image without a UAC prompt. Microsoft
Store policy rejects apps that require elevation for core functionality. Those
controls are disabled in the packaged build and remain available in the
portable GitHub build.

The Store edition therefore focuses on **updates, per-user tweaks, user
cleanup, reports, and read-only diagnostics**. If a customer needs SFC, DISM,
DNS repair, firewall editing, or driver cleanup, point them to the portable
build.

## What this package is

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

> **Store display name:** reserve and use **WMT Maintenance Tool**, not a name
> beginning with "Windows". Microsoft's trademark guidance says third-party
> app names should not begin with a Microsoft product or service name. The
> package identity can still use the Partner Center-assigned name; only the
> customer-facing display name needs the neutral form. The manifest template
> already uses `WMT Maintenance Tool`.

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
  writes to HKCR and is disabled in packaged mode. The custom context-menu
  builder defaults to a non-elevating command in the Store build.
- **No activation or driver-signature bypass code.** `Build-Msix.ps1` removes
  the MAS activation helper, the driver-signature bypass handler and state
  loader, and their UI/search references from the Store payload before
  compiling. The build fails if any identifying string survives. Hiding the
  buttons would not be enough because certification can inspect package
  contents.
- **No package-provider installer.** The Providers manager (Chocolatey, Scoop,
  npm, pip, and similar remote installers) is disabled in packaged mode.
  Scoop's elevated-install flag is removed from the Store payload.
- **WinGet stays available, user scope only.** Per-user WinGet operations work
  without elevation, and packaged-mode installs/upgrades pass `--scope user`.
  WMT's own WinGet row is skipped in packaged mode so it cannot try to replace
  the MSIX image.
- **.NET policy is per-user only.** The Store build can write an SDK
  roll-forward `global.json` in the user profile, but cannot set the
  machine-wide `DOTNET_ROLL_FORWARD` environment variable. The runtime and
  "Both" options are disabled in the packaged dialog.
- **No elevation prompt in normal use.** Admin-only buttons are disabled and
  their handlers repeat the packaged-mode guard, so search, automation, or a
  stale shortcut cannot reach a UAC prompt.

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
