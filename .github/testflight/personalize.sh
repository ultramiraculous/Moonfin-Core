#!/usr/bin/env bash
# Re-signs the iOS and tvOS projects for another Apple team and bundle ID.
#
#   BUNDLE_ID        e.g. com.example.moonfin (extensions get their usual suffixes)
#   TEAM_ID          the Apple team that signs the build
#   APP_GROUP        defaults to group.$BUNDLE_ID
#   KEEP_MANAGED     space-separated managed entitlements the team has been
#                    granted, e.g. "com.apple.developer.networking.multicast"
#   DISPLAY_NAME     optional iOS home screen name
set -euo pipefail

: "${BUNDLE_ID:?}" "${TEAM_ID:?}"
APP_GROUP="${APP_GROUP:-group.$BUNDLE_ID}"
KEEP_MANAGED="${KEEP_MANAGED:-}"

cd "$(git rev-parse --show-toplevel)"

MANAGED=(
  com.apple.developer.networking.multicast
  com.apple.developer.carplay-audio
)

strip_managed() {
  local plist="$1" key
  for key in "${MANAGED[@]}"; do
    case " $KEEP_MANAGED " in *" $key "*) continue ;; esac
    /usr/libexec/PlistBuddy -c "Delete :$key" "$plist" 2>/dev/null || true
  done
}

swap_group() {
  sed -i '' "s/group\.org\.moonfin\.app/$APP_GROUP/g" "$@"
}

# iOS reads its signing settings from the optional Local.xcconfig.
cp ios/Runner/RunnerRelease.entitlements ios/Flutter/LocalRunner.entitlements
cp ios/MoonfinWidgets/MoonfinWidgets.entitlements ios/Flutter/LocalWidgets.entitlements
swap_group ios/Flutter/LocalRunner.entitlements ios/Flutter/LocalWidgets.entitlements
strip_managed ios/Flutter/LocalRunner.entitlements
{
  echo "MOONFIN_BUNDLE_IDENTIFIER = $BUNDLE_ID"
  echo "MOONFIN_DEVELOPMENT_TEAM = $TEAM_ID"
  echo "MOONFIN_WIDGET_APP_GROUP = $APP_GROUP"
  echo "MOONFIN_ENTITLEMENTS = Flutter/LocalRunner.entitlements"
  echo "MOONFIN_WIDGET_ENTITLEMENTS = Flutter/LocalWidgets.entitlements"
  if [ -n "${DISPLAY_NAME:-}" ]; then
    echo "MOONFIN_BUNDLE_DISPLAY_NAME = $DISPLAY_NAME"
  fi
} > ios/Flutter/Local.xcconfig

# tvOS has its signing settings in the project and the app group in code.
sed -i '' \
  -e "s/PRODUCT_BUNDLE_IDENTIFIER = org\.moonfin\.app/PRODUCT_BUNDLE_IDENTIFIER = $BUNDLE_ID/" \
  -e "s/DEVELOPMENT_TEAM = [A-Z0-9]*;/DEVELOPMENT_TEAM = $TEAM_ID;/" \
  tvos/Runner.xcodeproj/project.pbxproj
for f in $(grep -rl 'group\.org\.moonfin\.app' tvos --include='*.entitlements' --include='*.swift' || true); do
  swap_group "$f"
done
for f in tvos/Runner/Runner.entitlements tvos/MoonfinTopShelf/MoonfinTopShelf.entitlements; do
  strip_managed "$f"
done

if grep -rq 'group\.org\.moonfin\.app\|CCBYLPUSVH' tvos ios/Flutter/Local*.entitlements; then
  echo "::error::upstream signing settings are still in the tvOS or iOS project"
  grep -rn 'group\.org\.moonfin\.app\|CCBYLPUSVH' tvos ios/Flutter/Local*.entitlements
  exit 1
fi
echo "Signing for $TEAM_ID as $BUNDLE_ID (app group $APP_GROUP)"
