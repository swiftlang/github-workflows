#!/bin/bash
##===----------------------------------------------------------------------===##
##
## This source file is part of the Swift.org open source project
##
## Copyright (c) 2026 Apple Inc. and the Swift project authors
## Licensed under Apache License v2.0 with Runtime Library Exception
##
## See https://swift.org/LICENSE.txt for license information
## See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
##
##===----------------------------------------------------------------------===##

set -euo pipefail

# Picks a simulator for an xcodebuild target whose test_destination is `auto`, and
# prints its destination (e.g. `id=1A2B3C4D-...`).
#
# We can't hardcode a device name like `name=Apple Watch Ultra 3 (49mm)`, because
# each Xcode ships its own simulator device set, and a CI runner carries several
# Xcodes at once. Rarely is a single device name valid across all of them. A name
# alone also doesn't pin the OS version, so xcodebuild could pick a runtime that
# belongs to a different Xcode, and we don't want to test on a random OS version.
#
# So instead, we look up the simulator at run time, for the Xcode that
# DEVELOPER_DIR selects, for a given platform:
#
# 1. Read the OS version (e.g. 27.2) from that Xcode's simulator SDK.
# 2. Find an available simulator runtime for the platform with the same major and
#    minor version. A runtime can have a patch version the SDK doesn't (e.g. 27.0.1
#    for SDK 27.0), and if several match, we take the newest. Of several with that
#    version, we take the general one over one made for a single device.
# 3. Pick the newest model among the available devices on that runtime, looking only
#    at the platform's own family (e.g. iPhone for iOS, Apple TV for tvOS), never at
#    another kind of device the runtime also supports. "Newest" means the device
#    type that requires the newest OS, and ties go to the first by name.
#
# This way, the same Xcode and simulators always give the same device, and a new
# Xcode automatically picks the newest device from its own set, without us having to
# update anything. Note that different Xcodes can pick different devices, and that's
# a feature here, not a bug.
#
# Arguments:
#   $1: Platform: 'iOS', 'watchOS', 'tvOS', or 'visionOS'.
#
# Environment variables:
#   PICK_SIMULATOR_SDKS_FILE   - A file with `xcodebuild -showsdks -json` output, used
#                                instead of running it. Only used by the tests.
#   PICK_SIMULATOR_SIMCTL_FILE - A file with `xcrun simctl list --json` output, used
#                                instead of running it. Only used by the tests.

platform="${1:-}"

log() { echo "** $*" >&2; }

# The SDK and runtime name each platform differently, and the family is what a
# device type reports as its productFamily. A device of any other family is never
# picked, even when it is the only one.
case "$platform" in
  iOS) sdk="iphonesimulator" runtime_platform="iOS" family="iPhone" ;;
  watchOS) sdk="watchsimulator" runtime_platform="watchOS" family="Apple Watch" ;;
  tvOS) sdk="appletvsimulator" runtime_platform="tvOS" family="Apple TV" ;;
  visionOS) sdk="xrsimulator" runtime_platform="xrOS" family="Apple Vision" ;;
  *)
    log "ERROR: no simulator to pick for platform '$platform'; the platforms are iOS, watchOS, tvOS and visionOS."
    exit 1
    ;;
esac

if [[ -n "${PICK_SIMULATOR_SDKS_FILE:-}" ]]; then
  sdks_json=$(cat "$PICK_SIMULATOR_SDKS_FILE")
else
  sdks_json=$(/usr/bin/xcodebuild -showsdks -json)
fi
if [[ -n "${PICK_SIMULATOR_SIMCTL_FILE:-}" ]]; then
  simctl_json=$(cat "$PICK_SIMULATOR_SIMCTL_FILE")
else
  simctl_json=$(/usr/bin/xcrun simctl list --json)
fi

sdk_version=$(jq -r --arg sdk "$sdk" '
  [.[] | select(.platform == $sdk)] | first | .sdkVersion // empty
' <<<"$sdks_json")
if [[ -z "$sdk_version" ]]; then
  sdk_names=$(jq -r '[.[].canonicalName] | unique | join(", ")' <<<"$sdks_json")
  log "ERROR: the selected Xcode has no $sdk SDK to test $platform on. Its SDKs: ${sdk_names:-none}."
  exit 1
fi

# Version numbers compare by component, so 27.10 is newer than 27.9, and a missing
# minor version reads as 0.
version_functions='
  def components: split(".") | map(tonumber? // 0);
  def major_minor: (components + [0, 0])[:2];
'

# Several runtimes can share the newest version: next to the general one, a device
# can ship with a runtime of its own (e.g. iOS-27-2-iPhone19-4 beside iOS-27-2),
# made for that one device. The general one, supporting the most device types, is
# used, and the identifier decides the rest, so the pick never depends on the order
# simctl lists runtimes in.
runtime=$(jq -c --arg platform "$runtime_platform" --arg version "$sdk_version" "$version_functions"'
  [.runtimes[]
    | select(.platform == $platform and .isAvailable == true)
    | select((.version | major_minor) == ($version | major_minor))] as $matching
  | ($matching | map(.version | components) | max) as $newest
  | [$matching[] | select((.version | components) == $newest)]
  | sort_by([-(.supportedDeviceTypes // [] | length), .identifier]) | first // empty
' <<<"$simctl_json")
if [[ -z "$runtime" ]]; then
  available=$(jq -r --arg platform "$runtime_platform" '
    [.runtimes[] | select(.platform == $platform and .isAvailable == true) | .version] | join(", ")
  ' <<<"$simctl_json")
  log "ERROR: no available $platform $sdk_version simulator runtime matches the selected Xcode's $sdk SDK." \
    "The available $platform runtimes are: ${available:-none}." \
    "Install the matching one, for example with \`xcodebuild -downloadPlatform $platform\`, or set test_destination."
  exit 1
fi
runtime_identifier=$(jq -r '.identifier' <<<"$runtime")
runtime_name=$(jq -r '.name // .identifier' <<<"$runtime")
# Logged with the pick, since two runtimes can share a name and version.
runtime_details=$(jq -r '[.identifier, (.buildversion // empty | "build \(.)")] | join(", ")' <<<"$runtime")

# minRuntimeVersion is an integer, 27.0.0 being 0x1B0000, so it sorts as written.
# A device type without one sorts as the oldest, leaving those to the name.
device=$(jq -c --arg runtime "$runtime_identifier" --arg family "$family" '
  (.devicetypes // [] | map({key: .identifier, value: .}) | from_entries) as $types
  | [.devices[$runtime] // [] | .[]
      | select(.isAvailable == true and $types[.deviceTypeIdentifier].productFamily == $family)]
  | sort_by([-($types[.deviceTypeIdentifier].minRuntimeVersion // 0), .name]) | first // empty
' <<<"$simctl_json")
if [[ -z "$device" ]]; then
  log "ERROR: the $runtime_name simulator runtime has no available $family devices to test $platform on." \
    "Create one with \`xcrun simctl create\`, or set test_destination."
  exit 1
fi
device_name=$(jq -r '.name' <<<"$device")
device_udid=$(jq -r '.udid' <<<"$device")

log "$platform test: picked $device_name ($device_udid) on $runtime_name ($runtime_details) for the $sdk$sdk_version SDK"
echo "id=$device_udid"
