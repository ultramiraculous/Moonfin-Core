#!/bin/sh
. "$(dirname "$0")/common.sh"

git clone --depth 1 --branch "$FLUTTER_VERSION" https://github.com/flutter/flutter.git "$HOME/flutter"
export PATH="$HOME/flutter/bin:$PATH"
flutter precache --ios
flutter pub get

./ios/game_host/fetch_cores.sh
./ios/game_host/wrap_frameworks.sh

flutter build ios --release --no-codesign --config-only \
  --build-number="$BUILD_NUMBER" \
  --dart-define=DISTRIBUTION_CHANNEL=ios_signed
cd ios && pod install
