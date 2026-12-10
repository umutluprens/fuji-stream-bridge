# Fuji Stream Bridge

Fuji Stream Bridge is a bilingual Turkish/English macOS menu-bar app that sends Fujifilm X‑S10 USB live view to OBS through Syphon and to compatible conferencing apps through the OBS Virtual Camera extension.

## Build

Requirements: macOS 26+, Xcode 15+, Homebrew, and `libgphoto2` for the legacy configuration code that is still included in this first release.

```sh
brew install libgphoto2
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  VERSION=0.1.0 bash scripts/package_release_zip.sh
```

## Open-source notices

- Direct Fujifilm USB/PTP transport and live-view flow: adapted from PTP Webcam, GPL‑3.0-or-later.
- Original application base: Spiggot, BSD-2-Clause.
- Syphon.framework: BSD-3-Clause.
- libgphoto2: LGPL-2.1.

See `Spiggot/Licenses.txt`, `Spiggot/GPL-3.txt`, and `Spiggot/LGPL-2.1.txt`.
