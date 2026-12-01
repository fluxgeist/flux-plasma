#!/bin/bash
# Builds the Flux Plasma VCV Rack 2 module on this Mac and installs it into Rack.
# Usage: open Terminal, then:  bash ~/Documents/KleinBottle/VCVRack/build_mac.sh
# Needs the Xcode command line tools (you have them if Xcode is installed) and an internet
# connection the first time, to download the Rack SDK (about 20 MB, kept next to this script).
set -euo pipefail
cd "$(dirname "$0")"

SDK_VERSION="${SDK_VERSION:-2.6.4}"
if [ "$(uname -m)" = "arm64" ]; then PLAT=mac-arm64; else PLAT=mac-x64; fi

if ! xcode-select -p >/dev/null 2>&1; then
	echo "The Xcode command line tools are missing. Run:  xcode-select --install   then run this script again."
	exit 1
fi

if [ ! -f Rack-SDK/plugin.mk ]; then
	echo "Downloading the Rack SDK $SDK_VERSION ($PLAT)..."
	curl -fL --progress-bar -o Rack-SDK.zip "https://vcvrack.com/downloads/Rack-SDK-$SDK_VERSION-$PLAT.zip" || {
		echo "Download failed. Check https://vcvrack.com/downloads/ for the current SDK version and run:"
		echo "  SDK_VERSION=<version> bash $0"
		exit 1
	}
	unzip -q -o Rack-SDK.zip
	rm Rack-SDK.zip
fi

echo "Building..."
rm -rf dist
# Uses Makefile, or Makefile.rack where the file had to be named that way.
# SLUG/VERSION are given here so the build doesn't need jq. `make dist` builds, strips, fixes the
# libRack link and signs the plugin into dist/Fluxgeist; its last step (zstd packaging) is optional.
MK=Makefile; [ -f Makefile ] || MK=Makefile.rack
VERSION=$(sed -n 's/.*"version": *"\([^"]*\)".*/\1/p' plugin.json)
make -f "$MK" -j"$(sysctl -n hw.ncpu)" RACK_DIR=Rack-SDK SLUG=Fluxgeist VERSION="$VERSION" dist || true
if [ ! -f dist/Fluxgeist/plugin.dylib ]; then
	echo "Build failed, see the messages above."
	exit 1
fi

DEST_ROOT="$HOME/Library/Application Support/Rack2/plugins-$PLAT"
mkdir -p "$DEST_ROOT"
rm -rf "$DEST_ROOT/Fluxgeist"
cp -R dist/Fluxgeist "$DEST_ROOT/Fluxgeist"
echo
echo "Installed to: $DEST_ROOT/Fluxgeist"
echo "Restart VCV Rack, then find it in the module browser under Fluxgeist > Flux Plasma."
