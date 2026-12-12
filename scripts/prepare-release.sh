#!/bin/bash
# Prepare a signed update from the notarized .app exported by Xcode Organizer.
set -euo pipefail

fail() { echo "$*" >&2; exit 1; }
[[ $# -eq 3 ]] || fail "Usage: $0 <exported .app> <Sparkle bin directory> <new output directory>"
app=$1
tools=$2
output=$3
repo='PicoSandbox'
bundle_id='com.starlingprotocol.pico-sandbox'
repo_url="https://github.com/PicoMLX/$repo"
feed_url="https://picomlx.github.io/$repo/appcast.xml"
source_dir=$(cd "$(dirname "$0")/.." && pwd)
feed="$source_dir/updates/appcast.xml"

[[ -d "$app" && $(basename "$app") == 'Pico Sandbox.app' ]] || fail "Expected the exported Pico Sandbox.app"
[[ ! -e "$output" ]] || fail "Choose a new output directory to avoid reusing stale archives."
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist"; }
version=$(plist CFBundleShortVersionString)
build=$(plist CFBundleVersion)
[[ $version =~ ^[0-9]+(\.[0-9]+){0,2}$ && $build =~ ^[1-9][0-9]*$ ]] || fail "Use a numeric stable version and a positive integer build."
[[ $(plist CFBundleIdentifier) == "$bundle_id" && $(plist SUFeedURL) == "$feed_url" ]] || fail "Unexpected app identity or update feed."
existing=$(/usr/bin/xmllint --xpath "count(/rss/channel/item/*[local-name()='version' and number(.) >= $build])" "$feed")
[[ $existing == 0 ]] || fail "Build $build must be higher than every published build."

/usr/bin/codesign --verify --deep --strict "$app"
# A leading "=" tells codesign to parse the requirement as text instead of a file path.
/usr/bin/codesign --verify -R '=anchor apple generic and certificate leaf[subject.OU] = "TPKP4XK352" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$app"
/usr/bin/xcrun stapler validate "$app"
public_key=$("$tools/generate_keys" --account "$bundle_id" -p)
[[ -n $public_key && $(plist SUPublicEDKey) == "$public_key" ]] || fail "The embedded public key differs from the $bundle_id Keychain account."

tag="$version-$build"
asset="$repo-$tag.zip"
asset_url="$repo_url/releases/download/$tag/$asset"
# Work beside the destination so the final rename stays on the same filesystem.
stage=$(mktemp -d "$(dirname "$output")/prepare-release.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
cp "$feed" "$stage/appcast.xml"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app" "$stage/$asset"
"$tools/generate_appcast" --account "$bundle_id" --maximum-deltas 0 \
    --download-url-prefix "$repo_url/releases/download/$tag/" \
    --link "$repo_url/releases/tag/$tag" "$stage"

# Sparkle can skip an unusable archive with a warning. Verify the exact item before releasing.
item="/rss/channel/item[*[local-name()='version']='$build']"
enclosure="$item/enclosure[@url='$asset_url']"
xpath() { /usr/bin/xmllint --xpath "$1" "$stage/appcast.xml"; }
[[ $(xpath "string($item/*[local-name()='shortVersionString'])") == "$version" ]] || fail "Marketing version mismatch."
[[ $(xpath "string($item/*[local-name()='minimumSystemVersion'])") == $(plist LSMinimumSystemVersion) ]] || fail "Minimum macOS version mismatch."
[[ $(xpath "count($enclosure)") == 1 ]] || fail "Generated feed is missing the release asset."
[[ $(xpath "string($enclosure/@length)") == $(stat -f %z "$stage/$asset") ]] || fail "Archive length mismatch."
signature=$(xpath "string($enclosure/@*[local-name()='edSignature'])")
[[ -n $signature ]] || fail "Missing update signature."
"$tools/sign_update" --account "$bundle_id" --verify "$stage/$asset" "$signature"

mv "$stage" "$output"
trap - EXIT
echo "Prepared $output/$asset and $output/appcast.xml for release tag $tag."
