<p align="center">
  <img src="assets/Driver-Extractor.png" alt="Driver Extractor icon" width="128">
</p>

# Driver Extractor

Take the drivers out of driver installers, and out of this PC, each labelled with what it is for.

![Version](https://img.shields.io/badge/version-v1.01-blue) ![Platform](https://img.shields.io/badge/platform-Windows-0078D6) ![PowerShell](https://img.shields.io/badge/PowerShell-5.1-5391FE) ![Licence](https://img.shields.io/badge/licence-MIT-green) ![Last commit](https://img.shields.io/github/last-commit/jason4bury/Driver-Extractor)

## ✨ Features

Driver Extractor is a PowerShell/WPF tool that unpacks the drivers from driver installers (the `.exe` and `.zip` files on makers' websites) without running them, names each one after what it's for, and saves them so they can be put on any PC with Windows' own tools.

- **Driver installers**: `.exe`, `.zip`, `.cab`, `.msi` and `.7z`, opened with 7-Zip and Windows' own tools. Installers inside installers, cabs, Windows Installer packages and the cabs packed inside WiX "Burn" bundles (such as Intel's) are opened too, a few levels deep. Nothing is ever run or installed.
- **Folders**: the drivers in a folder and its subfolders, and the drivers inside any installers there. Nothing is written to the folder.
- **This PC's drivers**: every driver from other companies, copied out with Windows' DISM tool (one permission prompt) and named after the device using it.
- **Labelled from the driver itself**: each `.inf` is read for its kind (Network, Graphics, Sound, Bluetooth, Card reader, Chipset and system ...), the devices it's for, maker, version, date and whether it's for 64-bit or 32-bit Windows. For example *Card reader: Realtek PCIE CardReader* or *Network: Intel(R) Ethernet Connection I219-V (and 39 more)*.
- **Only what's needed**: for each driver, the `.inf`, its catalog and only the files the `.inf` asks for are saved, not the setup programs around them. The same driver found twice is listed once; drivers that won't install here (32-bit only) or are missing files aren't ticked.
- **Printers are left out**: printers are best put on with the maker's full setup program, so printer drivers (and the scanner and USB parts named after the same printer) are never listed. A driver installer that holds a printer driver is copied whole into a `Printer` folder beside the sets when you save.
- **Saved as a set**: one folder per driver, `drivers.csv` (opens right in Excel), `drivers.json` (the same list Driver Backup writes, so Driver Backup and other tools can read it), **Install these drivers.cmd** and `How to install.txt`.
- Find box (with Clear), a Kind filter, drag and drop, and a Get 7-Zip button. Light and dark looks, Help and an About box.

## 🖼️ Screenshots

![Driver Extractor: drivers found in network, card reader and touchpad installers](docs/screenshots/main-window.png)

## 📋 Requirements

- Windows 10 or 11.
- Windows PowerShell 5.1 (built into Windows) with .NET Framework 4.7.2 or later.
- [7-Zip](https://www.7-zip.org/) for `.exe` and `.7z` installers (the app's **Get 7-Zip** button installs it with winget). Folders, `.zip`, `.cab` and `.msi` files work without it.
- Administrator rights only for **This PC's drivers** (Windows asks once). Installers and folders don't need them.

## 📦 Installation

1. Download `Driver-Extractor-v1.01.zip` from the [latest release](../../releases/latest) and unzip it wherever you like to keep it.
2. Double-click **Driver Extractor.cmd** in the unzipped folder. It makes a **Driver Extractor** shortcut there and in the Start menu, and starts the tool. From then on, use the shortcut, the Start menu or a pinned taskbar button.

Nothing is installed and no Windows settings are changed. The shortcut runs the script with PowerShell's execution policy bypassed for that run only.

**From the repo:** clone it and double-click **Start Driver Extractor.cmd**.

### Why no exe

Home tools used to ship as PS2EXE exes, and antivirus programs (ESET among them) kept flagging those exes as generic trojans by mistake. A plain script and a shortcut give the same one-click start without the false alarms, and you can read exactly what runs.

### Build a release

Double-click **Build.cmd** in the repo folder. It reads `build.json`, checks every script for syntax errors and that `$script:AppVersion` matches the newest `CHANGELOG.md` entry, runs PSScriptAnalyzer if it's installed, copies the release files into `..\Builds\Driver Extractor v<version>\`, zips that folder for the GitHub release, refreshes `..\Builds\Driver Extractor.lnk` (what the Home Launcher starts) and scans the result with ESET's command-line scanner if it's installed.

## 🚀 Usage

1. Start Driver Extractor (the shortcut, the Start menu, or **Driver Extractor.cmd**).
2. On the left, **Add installers...**, **Add folder...** and/or **Add this PC's drivers** (or drop files and folders on the window).
3. Press **Find drivers**. The installers are unpacked into a temporary folder (emptied when the app closes) and every driver is listed with its label.
4. Tick the drivers you want and press **Save ticked drivers**, then name the set.

**To install a saved set**, double-click **Install these drivers.cmd** in it, or from an administrator command prompt:

```text
pnputil /add-driver "<the set>\drivers\*.inf" /subdirs /install
```

A driver whose device isn't plugged in is kept ready for when it is.

## ⚙️ Configuration

**Where settings live:** everything Driver Extractor stores is in `%APPDATA%\Driver Extractor\`. It stays on your PC and is never inside the repo or the `Builds\` folder, so rebuilding or updating can't touch it.

- `settings.json`: where sets are saved, a 7z.exe chosen by hand, the last folder used, and the look.
- `Driver Extractor.log`: what was found and saved, and anything that went wrong.

Sets are saved in `Documents\Driver Extractor` unless you choose another folder (**Change...** at the bottom). Unpacked installers go in `%TEMP%\Driver Extractor` while the app is open.

## 📝 Changelog

See [CHANGELOG.md](CHANGELOG.md).

## 📄 Licence

[MIT](LICENSE). Copyright (c) 2026 Jason Rhodes.

Created by Jason Rhodes, built with Claude (Anthropic).
