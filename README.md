# Fuji Stream Bridge

Fuji Stream Bridge is a macOS menu bar app that streams live view from a Fujifilm X-S10 over USB to OBS through Syphon, and to video call apps through the OBS Virtual Camera.

Fuji Stream Bridge, Fujifilm X-S10 kamerasının USB üzerinden canlı görüntüsünü macOS menü çubuğundan OBS'e (Syphon) ve OBS Sanal Kamerası üzerinden video görüşme uygulamalarına aktarır.

## Requirements

macOS 26 or later, Xcode 15 or later, Homebrew, and a Fujifilm X-S10 connected over USB.

## Build

Run brew install libgphoto2, then bash scripts/bootstrap_deps.sh. Open Spiggot.xcodeproj in Xcode and build. bootstrap_deps.sh fetches Syphon.framework into Frameworks/. To package a release zip, run bash scripts/package_release_zip.sh.

## Notes

The OBS Virtual Camera output needs OBS Studio to be installed and run once so its camera extension is activated.

## Open-source notices

Direct Fujifilm USB/PTP transport and live-view flow is adapted from PTP Webcam (GPL-3.0-or-later). The original application base is Spiggot (BSD-2-Clause). Syphon.framework is BSD-3-Clause. libgphoto2 is LGPL-2.1. See Spiggot/Licenses.txt, Spiggot/GPL-3.txt and Spiggot/LGPL-2.1.txt.
