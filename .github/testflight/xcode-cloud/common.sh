# Sourced by the ci_post_clone.sh scripts. Reads the toolchain pins from the
# upstream build workflow so they move with upstream.
set -euo pipefail

cd "$CI_PRIMARY_REPOSITORY_PATH"

pin() {
  sed -n "s/^  $1: '\(.*\)'/\1/p" .github/workflows/build.yml | head -1
}
FLUTTER_VERSION=$(pin FLUTTER_VERSION)
FLUTTER_TVOS_REF=$(pin FLUTTER_TVOS_REF)
BUILD_NUMBER="${CI_BUILD_NUMBER:-1}"

export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1
export LC_ALL=en_US.UTF-8 LANG=en_US.UTF-8
command -v pod >/dev/null || brew install cocoapods
