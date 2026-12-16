#!/bin/sh
. "$(dirname "$0")/common.sh"

git clone --depth 1 --branch "$FLUTTER_TVOS_REF" https://github.com/fluttertv/flutter-tvos.git "$HOME/flutter-tvos"
export PATH="$HOME/flutter-tvos/bin:$PATH"
flutter-tvos precache
flutter-tvos pub get

# The tool build stops at signing, after it has written the build settings
# and assets the Xcode archive uses.
flutter-tvos build tvos --release --no-tree-shake-icons \
  --build-number="$BUILD_NUMBER" --dart-define=MOONFIN_TVOS=true || true
test -f tvos/Flutter/Generated.xcconfig
grep -q '^FLUTTER_ROOT=' tvos/Flutter/Generated.xcconfig \
  || echo "FLUTTER_ROOT=$HOME/flutter-tvos" >> tvos/Flutter/Generated.xcconfig
grep -q '^FLUTTER_BUILD_NUMBER=' tvos/Flutter/Generated.xcconfig \
  || echo "FLUTTER_BUILD_NUMBER=$BUILD_NUMBER" >> tvos/Flutter/Generated.xcconfig

python3 tvos/scripts/restore_tvos_plugins.py
(cd tvos && pod install)

DEST=tvos/Flutter/flutter_assets
rm -rf "$DEST" && mkdir -p "$DEST"
SRC=$(find build/tvos -maxdepth 3 -type d -path "*Release-appletvos/Runner.app/flutter_assets" | head -1)
if [ -n "$SRC" ]; then
  rsync -a "$SRC/" "$DEST/"
else
  rsync -a \
    --exclude='*-appletvos' --exclude='*-appletvsimulator' \
    --exclude='aot' --exclude='.last_build_id' \
    --exclude='kernel_blob.bin' --exclude='vm_snapshot_data' \
    --exclude='isolate_snapshot_data' \
    build/tvos/ "$DEST/"
fi
test -f "$DEST/fonts/MaterialIcons-Regular.otf"
test -f "$DEST/AssetManifest.bin"
