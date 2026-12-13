#!/bin/bash
# Run after `flutter create --platforms=macos .` (see .github/workflows/build-macos.yml).
set -euo pipefail
cd "$(dirname "$0")/.."
cp macos_overlay/MainFlutterWindow.swift macos/Runner/MainFlutterWindow.swift

for f in macos/Runner/DebugProfile.entitlements macos/Runner/Release.entitlements; do
  /usr/libexec/PlistBuddy -c "Set :com.apple.security.app-sandbox false" "$f"
  for k in com.apple.security.device.bluetooth com.apple.security.network.client com.apple.security.network.server; do
    /usr/libexec/PlistBuddy -c "Add :$k bool true" "$f" 2>/dev/null || /usr/libexec/PlistBuddy -c "Set :$k true" "$f"
  done
done

plutil -replace NSBluetoothAlwaysUsageDescription -string "Zinarix Watch usa Bluetooth para conectarse a tu Redmi Watch." macos/Runner/Info.plist
plutil -replace LSMinimumSystemVersion -string "10.15" macos/Runner/Info.plist

X=macos/Runner/Configs/AppInfo.xcconfig
sed -i '' 's/^PRODUCT_NAME = .*/PRODUCT_NAME = Zinarix Watch/' "$X"
sed -i '' 's/^PRODUCT_BUNDLE_IDENTIFIER = .*/PRODUCT_BUNDLE_IDENTIFIER = mx.metta.zinarixwatch/' "$X"

# App icon from the brand mark.
ICON=assets/brand/zinarix_mark.png
SET=macos/Runner/Assets.xcassets/AppIcon.appiconset
for png in "$SET"/*.png; do
  size=$(sips -g pixelWidth "$png" | awk '/pixelWidth/ {print $2}')
  sips -z "$size" "$size" "$ICON" --out "$png" >/dev/null
done
echo "macOS overlay applied"
