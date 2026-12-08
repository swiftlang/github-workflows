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

# Tests that matrix/pick-simulator.sh picks the simulator runtime matching the
# selected Xcode's SDK, and the same device every time, from recorded
# `xcodebuild -showsdks -json` and `xcrun simctl list --json` output.
#
# Needs only jq, so it runs on Linux as well as macOS.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PICK="${REPO_ROOT}/.github/workflows/scripts/matrix/pick-simulator.sh"

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
PICK_LOG="$WORKDIR/pick.log"

failures=0

expect() {
    local description="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        echo "ok - $description"
    else
        echo "FAILED - $description: expected [$expected], got [$actual]"
        failures=$((failures + 1))
    fi
}

expect_contains() {
    local description="$1" needle="$2" haystack="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        echo "ok - $description"
    else
        echo "FAILED - $description: [$needle] not found in [$haystack]"
        failures=$((failures + 1))
    fi
}

# pick <platform> <sdks_json> <simctl_json> - echoes the destination and then the
# exit status on a line of its own; the log is left in $PICK_LOG.
pick() {
    local platform="$1"
    printf '%s' "$2" >"$WORKDIR/sdks.json"
    printf '%s' "$3" >"$WORKDIR/simctl.json"
    local destination status
    destination=$(PICK_SIMULATOR_SDKS_FILE="$WORKDIR/sdks.json" \
        PICK_SIMULATOR_SIMCTL_FILE="$WORKDIR/simctl.json" \
        "$PICK" "$platform" 2>"$PICK_LOG")
    status=$?
    printf '%s\n%s' "$destination" "$status"
}

# sdk <platform> <version> - one `xcodebuild -showsdks -json` entry.
sdk() {
    jq -n --arg platform "$1" --arg version "$2" '{
        canonicalName: ($platform + $version),
        platform: $platform,
        sdkVersion: $version
    }'
}

# runtime <platform> <version> [is_available] - one runtime, with an
# identifier unique to its version.
runtime() {
    jq -n --arg platform "$1" --arg version "$2" \
        --argjson available "${3:-true}" '{
        identifier: ("com.apple.CoreSimulator.SimRuntime." + $platform + "-" + ($version | gsub("\\."; "-"))),
        name: ($platform + " " + $version),
        platform: $platform,
        version: $version,
        isAvailable: $available
    }'
}

# device <name> <udid> <family> [min_os] [is_available] - one device, with a device
# type of its own. The family is phone, pad, watch, tv, vision, or a productFamily
# as written. min_os, such as 27.0, becomes the device type's minRuntimeVersion in
# CoreSimulator's encoding, and the device type has none when it is left empty.
device() {
    jq -n --arg name "$1" --arg udid "$2" --arg family "$3" --arg min_os "${4:-}" \
        --argjson available "${5:-true}" '{
        name: $name, udid: $udid, deviceTypeIdentifier: ("type-" + $udid), isAvailable: $available,
        _type: ({
            identifier: ("type-" + $udid),
            productFamily: ({phone: "iPhone", pad: "iPad", watch: "Apple Watch", tv: "Apple TV",
                vision: "Apple Vision"}[$family] // $family)
        } + if $min_os == "" then {} else {
            minRuntimeVersion: ($min_os | split(".") | map(tonumber) + [0, 0, 0]
                | .[0] * 65536 + .[1] * 256 + .[2])
        } end)
    }'
}

# simctl <runtimes_json_array> <devices_by_runtime_json_object> - a whole
# `xcrun simctl list --json`, listing the device types of the devices it holds.
simctl() {
    jq -n --argjson runtimes "$1" --argjson devices "$2" '{
        devicetypes: [$devices[][]._type],
        runtimes: $runtimes,
        devices: ($devices | map_values(map(del(._type)))),
        pairs: {}
    }'
}

watch_sdk_27=$(jq -n --argjson a "$(sdk watchsimulator 27.0)" --argjson b "$(sdk watchos 27.0)" '[$b, $a]')
watch_ultra_3="$(device "Apple Watch Ultra 3 (49mm)" U3-26-2 watch)"

# The failure this script exists for: every watchOS runtime is listed whatever the
# Xcode, and a name chosen for one Xcode is missing from the next. The runtime has
# to be the one matching the SDK, and the device one that runtime has.
several_xcodes_simctl=$(simctl \
    "$(jq -n --argjson a "$(runtime watchOS 26.2)" --argjson b "$(runtime watchOS 26.5)" \
        --argjson c "$(runtime watchOS 27.0)" '[$a, $b, $c]')" \
    "$(jq -n --argjson u3a "$watch_ultra_3" \
        --argjson u3b "$(device "Apple Watch Ultra 3 (49mm)" U3-26-5 watch)" \
        --argjson u4 "$(device "Apple Watch Ultra 4 (49mm)" U4-27-0 watch)" '{
        "com.apple.CoreSimulator.SimRuntime.watchOS-26-2": [$u3a],
        "com.apple.CoreSimulator.SimRuntime.watchOS-26-5": [$u3b],
        "com.apple.CoreSimulator.SimRuntime.watchOS-27-0": [$u4]
    }')")
result=$(pick watchOS "$watch_sdk_27" "$several_xcodes_simctl")
expect "the runtime matching the SDK is used, not another Xcode's" "id=U4-27-0" "$(head -1 <<<"$result")"
expect "a successful pick exits 0" "0" "$(tail -1 <<<"$result")"
expect_contains "the pick is logged with the device, runtime and SDK" \
    "watchOS test: picked Apple Watch Ultra 4 (49mm) (U4-27-0) on watchOS 27.0 (com.apple.CoreSimulator.SimRuntime.watchOS-27-0) for the watchsimulator27.0 SDK" \
    "$(cat "$PICK_LOG")"

# An older Xcode on the same runner keeps its own runtime, rather than taking the
# newest one there is.
watch_sdk_26_2=$(jq -n --argjson a "$(sdk watchsimulator 26.2)" '[$a]')
expect "an older Xcode uses its own runtime, not the newest" "id=U3-26-2" \
    "$(head -1 <<<"$(pick watchOS "$watch_sdk_26_2" "$several_xcodes_simctl")")"

# Xcode 27 with only watchOS 26 runtimes installed has nothing to test on. Falling
# back to another runtime would test an OS the Xcode was not built for.
old_runtimes_only=$(simctl \
    "$(jq -n --argjson a "$(runtime watchOS 26.2)" --argjson b "$(runtime watchOS 26.5)" '[$a, $b]')" \
    "$(jq -n --argjson u3 "$watch_ultra_3" '{"com.apple.CoreSimulator.SimRuntime.watchOS-26-2": [$u3]}')")
result=$(pick watchOS "$watch_sdk_27" "$old_runtimes_only")
expect "no runtime matching the SDK fails" "1" "$(tail -1 <<<"$result")"
expect "a failed pick prints no destination" "" "$(head -1 <<<"$result")"
expect_contains "the failure names the SDK version and the runtimes there are" \
    "no available watchOS 27.0 simulator runtime matches the selected Xcode's watchsimulator SDK. The available watchOS runtimes are: 26.2, 26.5." \
    "$(cat "$PICK_LOG")"

# The device is the newest model, the one needing the newest OS, whatever order
# simctl lists them in, so the same runner always gives the same one. SE 3 sorts
# first by name but is older; Series 12 and Ultra 4 both need watchOS 27.0, and the
# tie goes to the name. A newer device that is unavailable is passed over.
unordered=$(simctl \
    "$(jq -n --argjson a "$(runtime watchOS 27.0)" '[$a]')" \
    "$(jq -n --argjson s "$(device "Apple Watch Series 12 (46mm)" S12 watch 27.0)" \
        --argjson a "$(device "Grandfather Clock (Unplugged)" CLOCK watch 27.1 false)" \
        --argjson se "$(device "Apple Watch SE 3 (40mm)" SE3 watch 26.0)" \
        --argjson u "$(device "Apple Watch Ultra 4 (49mm)" U4 watch 27.0)" '{
        "com.apple.CoreSimulator.SimRuntime.watchOS-27-0": [$s, $a, $u, $se]
    }')")
expect "the newest available model is picked, a tie going to the name" "id=S12" \
    "$(head -1 <<<"$(pick watchOS "$watch_sdk_27" "$unordered")")"
reordered=$(jq '.devices[] |= reverse' <<<"$unordered")
expect "the pick does not depend on the order simctl lists devices in" "id=S12" \
    "$(head -1 <<<"$(pick watchOS "$watch_sdk_27" "$reordered")")"

# A device type with no minRuntimeVersion sorts as the oldest, so without any the
# pick is the first by name.
no_minimums=$(jq '.devicetypes |= map(del(.minRuntimeVersion))' <<<"$unordered")
expect "without minimum OS versions the first by name is picked" "id=SE3" \
    "$(head -1 <<<"$(pick watchOS "$watch_sdk_27" "$no_minimums")")"

# A runtime can carry a patch version its SDK does not, and the newest of several
# matching ones is used.
patch_runtimes=$(simctl \
    "$(jq -n --argjson a "$(runtime iOS 27.0.1)" --argjson b "$(runtime iOS 27.0)" '[$a, $b]')" \
    "$(jq -n --argjson a "$(device "iPhone 17" OLD phone)" --argjson b "$(device "iPhone 17" NEW phone)" '{
        "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [$a],
        "com.apple.CoreSimulator.SimRuntime.iOS-27-0-1": [$b]
    }')")
ios_sdk_27=$(jq -n --argjson a "$(sdk iphonesimulator 27.0)" '[$a]')
expect "the newest runtime with the SDK's major and minor version is used" "id=NEW" \
    "$(head -1 <<<"$(pick iOS "$ios_sdk_27" "$patch_runtimes")")"

# Version components compare as numbers: 27.10 is newer than 27.9.
numeric_runtimes=$(simctl \
    "$(jq -n --argjson a "$(runtime iOS 27.1.10)" --argjson b "$(runtime iOS 27.1.9)" '[$a, $b]')" \
    "$(jq -n --argjson a "$(device "iPhone 17" TEN phone)" --argjson b "$(device "iPhone 17" NINE phone)" '{
        "com.apple.CoreSimulator.SimRuntime.iOS-27-1-10": [$a],
        "com.apple.CoreSimulator.SimRuntime.iOS-27-1-9": [$b]
    }')")
expect "runtime versions compare by number, not by text" "id=TEN" \
    "$(head -1 <<<"$(pick iOS "$(jq -n --argjson a "$(sdk iphonesimulator 27.1)" '[$a]')" "$numeric_runtimes")")"

# A device can ship with a runtime of its own, with the same version as the general
# one but a newer device on it. Seen on CI as iOS-27-2 and iOS-27-2-iPhone19-4,
# where the pick changed between runners with the order simctl listed them in. The
# general runtime, supporting the most device types, is used either way.
ios_sdk_27_2=$(jq -n --argjson a "$(sdk iphonesimulator 27.2)" '[$a]')
general_27_2=$(jq '. + {buildversion: "24B8117",
    supportedDeviceTypes: [{name: "iPhone 18 Pro"}, {name: "iPhone Duo"}, {name: "iPad (A16)"}]}' \
    <<<"$(runtime iOS 27.2)")
device_specific_27_2=$(jq '. + {identifier: (.identifier + "-iPhone19-4"), buildversion: "24B91016s",
    supportedDeviceTypes: [{name: "iPhone Duo"}]}' <<<"$(runtime iOS 27.2)")
two_runtimes_27_2=$(simctl \
    "$(jq -n --argjson a "$general_27_2" --argjson b "$device_specific_27_2" '[$a, $b]')" \
    "$(jq -n --argjson a "$(device "iPhone 18 Pro" GENERAL phone 27.0)" \
        --argjson b "$(device "iPhone Duo" SPECIFIC phone 27.2)" '{
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [$a],
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4": [$b]
    }')")
expect "of two runtimes with one version, the general one is used" "id=GENERAL" \
    "$(head -1 <<<"$(pick iOS "$ios_sdk_27_2" "$two_runtimes_27_2")")"
expect_contains "the pick is logged with the runtime's identifier and build" \
    "on iOS 27.2 (com.apple.CoreSimulator.SimRuntime.iOS-27-2, build 24B8117)" "$(cat "$PICK_LOG")"
expect "the runtime does not depend on the order simctl lists runtimes in" "id=GENERAL" \
    "$(head -1 <<<"$(pick iOS "$ios_sdk_27_2" "$(jq '.runtimes |= reverse' <<<"$two_runtimes_27_2")")")"

# Without supportedDeviceTypes, the identifier decides, in either order.
no_supported_types=$(jq '.runtimes |= map(del(.supportedDeviceTypes))' <<<"$two_runtimes_27_2")
expect "without supported device types the first identifier is used" "id=GENERAL" \
    "$(head -1 <<<"$(pick iOS "$ios_sdk_27_2" "$no_supported_types")")"
expect "and that too does not depend on the order" "id=GENERAL" \
    "$(head -1 <<<"$(pick iOS "$ios_sdk_27_2" "$(jq '.runtimes |= reverse' <<<"$no_supported_types")")")"

# An unavailable runtime is skipped, even when it matches, and is not offered as
# one of the runtimes there are.
skipped_runtimes=$(simctl \
    "$(jq -n --argjson a "$(runtime iOS 27.0 false)" '[$a]')" \
    "$(jq -n --argjson a "$(device "iPhone 17" UNAVAILABLE phone)" '{
        "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [$a]
    }')")
result=$(pick iOS "$ios_sdk_27" "$skipped_runtimes")
expect "an unavailable runtime is not used" "1" "$(tail -1 <<<"$result")"
expect_contains "an unavailable runtime is not listed as available" \
    "The available iOS runtimes are: none." "$(cat "$PICK_LOG")"

# iOS tests only on an iPhone, though the runtime also runs iPads, here a newer
# one that sorts first by name as well. Without an iPhone there is nothing to pick.
iphone_and_ipad=$(simctl \
    "$(jq -n --argjson a "$(runtime iOS 27.0)" '[$a]')" \
    "$(jq -n --argjson pad "$(device "iPad (A16)" PAD pad 27.0)" \
        --argjson phone "$(device "iPhone Air" PHONE phone 26.0)" '{
        "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [$pad, $phone]
    }')")
expect "iOS takes an iPhone over a newer iPad" "id=PHONE" \
    "$(head -1 <<<"$(pick iOS "$ios_sdk_27" "$iphone_and_ipad")")"
ipad_only=$(jq '.devices[] |= map(select(.udid == "PAD"))' <<<"$iphone_and_ipad")
result=$(pick iOS "$ios_sdk_27" "$ipad_only")
expect "iOS with no iPhone fails rather than taking an iPad" "1" "$(tail -1 <<<"$result")"
expect_contains "the failure names the family it looked for" \
    "the iOS 27.0 simulator runtime has no available iPhone devices to test iOS on" "$(cat "$PICK_LOG")"

# visionOS is xrsimulator to xcodebuild and xrOS to CoreSimulator.
vision=$(simctl \
    "$(jq -n --argjson a "$(runtime xrOS 27.0)" '[$a]')" \
    "$(jq -n --argjson a "$(device "Apple Vision Pro" AVP vision)" '{
        "com.apple.CoreSimulator.SimRuntime.xrOS-27-0": [$a]
    }')")
expect "visionOS is matched through the xrsimulator SDK and the xrOS runtime" "id=AVP" \
    "$(head -1 <<<"$(pick visionOS "$(jq -n --argjson a "$(sdk xrsimulator 27.0)" '[$a]')" "$vision")")"

# tvOS, for the last of the mappings, with a device of another family on the runtime
# that's newer and sorts first by name, but is never picked.
tv=$(simctl \
    "$(jq -n --argjson a "$(runtime tvOS 27.0)" '[$a]')" \
    "$(jq -n --argjson a "$(device "Apple TV 4K (3rd generation)" ATV tv 16.1)" \
        --argjson duck "$(device "A Rubber Duck Who Thinks It's a TV" DUCK "Rubber Duck" 27.0)" '{
        "com.apple.CoreSimulator.SimRuntime.tvOS-27-0": [$duck, $a]
    }')")
expect "tvOS takes an Apple TV, through the appletvsimulator SDK" "id=ATV" \
    "$(head -1 <<<"$(pick tvOS "$(jq -n --argjson a "$(sdk appletvsimulator 27.0)" '[$a]')" "$tv")")"

# A runtime with no devices created for it has nothing to test on.
no_devices=$(simctl "$(jq -n --argjson a "$(runtime watchOS 27.0)" '[$a]')" '{}')
result=$(pick watchOS "$watch_sdk_27" "$no_devices")
expect "a runtime with no devices fails" "1" "$(tail -1 <<<"$result")"
expect_contains "the failure names the runtime" \
    "the watchOS 27.0 simulator runtime has no available Apple Watch devices" "$(cat "$PICK_LOG")"

# An Xcode without the platform's simulator SDK has nothing to match a runtime to.
result=$(pick tvOS "$watch_sdk_27" "$tv")
expect "an Xcode with no simulator SDK for the platform fails" "1" "$(tail -1 <<<"$result")"
expect_contains "the failure lists the SDKs the Xcode has" \
    "has no appletvsimulator SDK to test tvOS on. Its SDKs: watchos27.0, watchsimulator27.0." \
    "$(cat "$PICK_LOG")"

# macOS and Catalyst test on the runner itself, so there is no simulator to pick.
result=$(pick macOS "$watch_sdk_27" "$tv")
expect "a platform without a simulator fails" "1" "$(tail -1 <<<"$result")"
expect_contains "the failure names the platform" "no simulator to pick for platform 'macOS'" "$(cat "$PICK_LOG")"

echo
if [[ "$failures" -eq 0 ]]; then
    echo "All simulator pick tests passed."
    exit 0
fi
echo "$failures simulator pick test(s) failed."
exit 1
