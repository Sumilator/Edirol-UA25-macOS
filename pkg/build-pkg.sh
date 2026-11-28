#!/bin/sh
# Build the macOS installer packages (run on a Mac after `make`):
#   build/UA-25-Driver.pkg            installs everything (double-click)
#   build/UA-25-Driver-Uninstall.pkg  removes everything
# Optional: PKG_SIGN="Developer ID Installer: Name (TEAMID)" to sign the packages.
set -e
cd "$(dirname "$0")/.."
VERSION=$(sed -n 's/.*kVersion = "\(.*\)".*/\1/p' common/ua25_core.h)
ID=com.sumilator.ua25.driver
B=build/pkg
rm -rf "$B"; mkdir -p "$B/root/Library/Audio/Plug-Ins/HAL" "$B/root/Library/Audio/MIDI Drivers" \
                       "$B/root/usr/local/bin" "$B/root/Applications"
cp -R build/UA25.driver "$B/root/Library/Audio/Plug-Ins/HAL/"
cp -R build/UA25MIDI.plugin "$B/root/Library/Audio/MIDI Drivers/"
cp build/ua25tool build/ua25ctl "$B/root/usr/local/bin/"
cp -R build/UA25Settings.app "$B/root/Applications/UA-25 Driver Settings.app"

# Install exactly where we say: stop Installer "relocating" bundles to copies it finds elsewhere
pkgbuild --analyze --root "$B/root" "$B/components.plist" >/dev/null
i=0; while /usr/libexec/PlistBuddy -c "Print :$i" "$B/components.plist" >/dev/null 2>&1; do
  /usr/libexec/PlistBuddy -c "Set :$i:BundleIsRelocatable false" "$B/components.plist" 2>/dev/null ||
    /usr/libexec/PlistBuddy -c "Add :$i:BundleIsRelocatable bool false" "$B/components.plist"
  i=$((i+1)); done
/usr/libexec/PlistBuddy -c "Print" "$B/components.plist"

pkgbuild --root "$B/root" --component-plist "$B/components.plist" --identifier "$ID" \
         --version "$VERSION" --scripts pkg/scripts --install-location / "$B/UA25-component.pkg"

sed "s/@VERSION@/$VERSION/g" pkg/distribution.xml > "$B/distribution.xml"
mkdir -p "$B/res"; cp pkg/resources/* "$B/res/"; cp LICENSE "$B/res/LICENSE.txt"
sed -i '' "s/@VERSION@/$VERSION/g" "$B/res/"*.html
SIGNARGS=""; [ -n "$PKG_SIGN" ] && SIGNARGS="--sign \"$PKG_SIGN\""
eval productbuild --distribution "$B/distribution.xml" --package-path "$B" \
     --resources "$B/res" $SIGNARGS build/UA-25-Driver.pkg

pkgbuild --nopayload --scripts pkg/uninstall-scripts --identifier "$ID.uninstall" \
         --version "$VERSION" "$B/uninstall-component.pkg"
eval productbuild --package "$B/uninstall-component.pkg" $SIGNARGS build/UA-25-Driver-Uninstall.pkg
echo "built build/UA-25-Driver.pkg and build/UA-25-Driver-Uninstall.pkg (version $VERSION)"
