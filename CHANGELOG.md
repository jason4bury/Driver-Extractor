# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), with versions numbered
`<major>.<minor>` and a two-digit minor (v1.00, v1.01 ... v1.10) to match the release folder names.

## [Unreleased]

## [1.01] - 2026-12-28

### Added
- **F1** opens Help, like the other Home apps. The Help button says so when you point at it.

## [1.00] - 2026-12-28
First release.

### Added
- Finds the drivers in driver installers (.exe, .zip, .cab, .msi, .7z), folders and this PC, without running anything.
- Installers are unpacked with 7-Zip and Windows' own tools, a few levels deep, including the cabs packed inside WiX "Burn" bundles. Get 7-Zip button (winget) and Choose 7z.exe....
- This PC's drivers are copied out with DISM (one permission prompt) and named after the devices using them.
- Every driver is labelled from its .inf: kind, devices, maker, version, date, 64-bit or 32-bit. The same driver found twice is listed once; ones that won't install here or are missing files aren't ticked.
- Printer drivers, and the scanner and USB parts of the same printer, are always left out; printer installers are copied into a Printer folder beside the sets instead.
- Saving a set keeps only the files each .inf needs, plus drivers.csv (Excel-safe), drivers.json (Driver Backup's format), Install these drivers.cmd and How to install.txt.
- Find box with Clear, Kind filter, Tick all / none, drag and drop, Stop.
- Light and dark looks, paged Help and an About box.
