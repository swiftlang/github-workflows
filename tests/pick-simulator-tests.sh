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

# Tests that matrix/pick-simulator.swift picks the simulator runtime Xcode pairs
# with the selected Xcode's SDK, and the same device every time, from recorded
# `xcodebuild -showsdks -json` and `xcrun simctl list --json` output and a
# downloadable index.
#
# Needs jq and Swift, so it runs on Linux as well as macOS.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PICK="${REPO_ROOT}/.github/workflows/scripts/matrix/pick-simulator.swift"

# Xcode's Swift on macOS, as job-runner-macos.sh runs the script, and the Swift on
# the PATH on Linux.
SWIFT=(swift)
if [[ "$(uname -s)" == "Darwin" ]]; then
    SWIFT=(/usr/bin/xcrun swift)
fi

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
PICK_LOG="$WORKDIR/pick.log"
INDEX_FILE="$WORKDIR/index.plist"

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

# index_plist <mappings_json_array> - a downloadable index holding only these
# sdkToSimulatorMappings, as an XML property list.
index_plist() {
    jq -r '
        def escape: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;");
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
        "<plist version=\"1.0\"><dict><key>sdkToSimulatorMappings</key><array>",
        (.[] | "<dict>" + (to_entries | map("<key>\(.key | escape)</key><string>\(.value | escape)</string>")
            | join("")) + "</dict>"),
        "</array></dict></plist>"
    ' <<<"$1"
}

# pick <platform> <sdks_json> <simctl_json> [<mappings_json_array>] - echoes the
# destination and then the exit status on a line of its own; the log is left in
# $PICK_LOG. The index is passed as INDEX_ARGUMENT when that is set, and as the path
# of the file holding the mappings otherwise.
pick() {
    local platform="$1"
    printf '%s' "$2" >"$WORKDIR/sdks.json"
    printf '%s' "$3" >"$WORKDIR/simctl.json"
    index_plist "${4:-[]}" >"$INDEX_FILE"
    local destination status
    destination=$(PICK_SIMULATOR_SDKS_FILE="$WORKDIR/sdks.json" \
        PICK_SIMULATOR_SIMCTL_FILE="$WORKDIR/simctl.json" \
        PICK_SIMULATOR_INDEX_FILE="${INDEX_ARGUMENT:-$INDEX_FILE}" \
        "${SWIFT[@]}" "$PICK" "$platform" 2>"$PICK_LOG")
    status=$?
    printf '%s\n%s' "$destination" "$status"
}

# sdk <platform> <version> <build> - one `xcodebuild -showsdks -json` entry.
sdk() {
    jq -n --arg platform "$1" --arg version "$2" --arg build "$3" '{
        canonicalName: ($platform + $version),
        platform: $platform,
        sdkVersion: $version,
        productBuildVersion: $build
    }'
}

# xcode_sdks <device_platform> <simulator_platform> <version> <build> - the device
# and simulator SDKs of one platform, as an Xcode ships them side by side.
xcode_sdks() {
    array "$(sdk "$1" "$3" "$4")" "$(sdk "$2" "$3" "$4")"
}

# runtime <platform> <version> <build> [is_available] - one runtime, with an
# identifier unique to its version.
runtime() {
    jq -n --arg platform "$1" --arg version "$2" --arg build "$3" \
        --argjson available "${4:-true}" '{
        identifier: ("com.apple.CoreSimulator.SimRuntime." + $platform + "-" + ($version | gsub("\\."; "-"))),
        name: ($platform + " " + $version),
        platform: $platform,
        version: $version,
        buildversion: $build,
        isAvailable: $available
    }'
}

# mapping <sdk_identifier> <sdk_build> <runtime_build> [affinity] - one
# sdkToSimulatorMappings entry, with no affinity when it is left empty, which Xcode
# reads as available.
mapping() {
    jq -n --arg sdk "$1" --arg sdk_build "$2" --arg runtime_build "$3" --arg affinity "${4:-}" '{
        sdkIdentifier: $sdk, sdkBuildUpdate: $sdk_build, simulatorBuildUpdate: $runtime_build
    } + if $affinity == "" then {} else {affinity: $affinity} end'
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

# array <json>... - the arguments as one JSON array.
array() {
    jq -s '.' <<<"$*"
}

first_line() { head -1 <<<"$1"; }
last_line() { tail -1 <<<"$1"; }

# The failure this script exists for: every watchOS runtime is listed whatever the
# Xcode, and a name chosen for one Xcode is missing from the next. The runtime has
# to be the one the index maps the SDK's build to, and the device one that runtime
# has. The device SDK of the same build is not the one tested on.
watch_sdk_27=$(xcode_sdks watchos watchsimulator 27.0 24R99)
watch_index=$(array "$(mapping watchos26.2 23S303 23S303)" "$(mapping watchos26.5 23T49 23T50)" \
    "$(mapping watchos27.0 24R99 24R101)")
watch_ultra_3="$(device "Apple Watch Ultra 3 (49mm)" U3-26-2 watch)"
several_xcodes_simctl=$(simctl \
    "$(array "$(runtime watchOS 26.2 23S303)" "$(runtime watchOS 26.5 23T50)" "$(runtime watchOS 27.0 24R101)")" \
    "$(jq -n --argjson u3a "$watch_ultra_3" \
        --argjson u3b "$(device "Apple Watch Ultra 3 (49mm)" U3-26-5 watch)" \
        --argjson u4 "$(device "Apple Watch Ultra 4 (49mm)" U4-27-0 watch)" '{
        "com.apple.CoreSimulator.SimRuntime.watchOS-26-2": [$u3a],
        "com.apple.CoreSimulator.SimRuntime.watchOS-26-5": [$u3b],
        "com.apple.CoreSimulator.SimRuntime.watchOS-27-0": [$u4]
    }')")
result=$(pick watchOS "$watch_sdk_27" "$several_xcodes_simctl" "$watch_index")
expect "the runtime the index maps the SDK to is used, not another Xcode's" "id=U4-27-0" "$(first_line "$result")"
expect "a successful pick exits 0" "0" "$(last_line "$result")"
expect_contains "the pick is logged with the device, runtime, SDK and why" \
    "watchOS test: picked Apple Watch Ultra 4 (49mm) (U4-27-0) on watchOS 27.0 (com.apple.CoreSimulator.SimRuntime.watchOS-27-0, build 24R101) for the watchsimulator27.0 SDK (build 24R99; available in the simulator index)" \
    "$(cat "$PICK_LOG")"

# An older Xcode on the same runner keeps its own runtime, rather than taking the
# newest one there is.
watch_sdk_26_2=$(xcode_sdks watchos watchsimulator 26.2 23S303)
expect "an older Xcode uses its own runtime, not the newest" "id=U3-26-2" \
    "$(first_line "$(pick watchOS "$watch_sdk_26_2" "$several_xcodes_simctl" "$watch_index")")"

# Xcode 27 with only watchOS 26 runtimes installed has nothing to test on. Falling
# back to another runtime would test an OS the Xcode was not built for.
old_runtimes_only=$(simctl \
    "$(array "$(runtime watchOS 26.2 23S303)" "$(runtime watchOS 26.5 23T50)")" \
    "$(jq -n --argjson u3 "$watch_ultra_3" '{"com.apple.CoreSimulator.SimRuntime.watchOS-26-2": [$u3]}')")
result=$(pick watchOS "$watch_sdk_27" "$old_runtimes_only" "$watch_index")
expect "no runtime Xcode would use fails" "1" "$(last_line "$result")"
expect "a failed pick prints no destination" "" "$(first_line "$result")"
expect_contains "the failure names the SDK, what the index maps it to, and the runtimes there are" \
    "none of the installed watchOS simulator runtimes is one Xcode pairs with the watchsimulator27.0 SDK (build 24R99). The simulator index maps that build to 24R101 (available). The installed watchOS runtimes are: 26.2 (23S303), 26.5 (23T50)." \
    "$(cat "$PICK_LOG")"

# Seen on CI: the index maps the iOS 26.2 SDK to 26.2 and to 26.3.1, and
# `xcodebuild -downloadAllPlatforms` installs only 26.3.1, the newer. That is the
# runtime Xcode uses, though its version isn't the SDK's.
ios_sdk_26_2=$(xcode_sdks iphoneos iphonesimulator 26.2 23C57)
ios_26_2_index=$(array "$(mapping iphoneos26.2 23C57 23C54)" "$(mapping iphoneos26.2 23C57 23D8133)")
redirected=$(simctl \
    "$(array "$(runtime iOS 26.3.1 23D8133)" "$(runtime iOS 26.5 23F77)")" \
    "$(jq -n --argjson a "$(device "iPhone 17e" SIXTEEN phone)" --argjson b "$(device "iPhone 17e" TWENTY_SIX_FIVE phone)" '{
        "com.apple.CoreSimulator.SimRuntime.iOS-26-3-1": [$a],
        "com.apple.CoreSimulator.SimRuntime.iOS-26-5": [$b]
    }')")
expect "an SDK the index maps to a runtime of another version uses that runtime" "id=SIXTEEN" \
    "$(first_line "$(pick iOS "$ios_sdk_26_2" "$redirected" "$ios_26_2_index")")"

# With both installed, Xcode takes the newest available one, as it downloads it.
both_26=$(simctl \
    "$(array "$(runtime iOS 26.2 23C54)" "$(runtime iOS 26.3.1 23D8133)")" \
    "$(jq -n --argjson a "$(device "iPhone 17" OWN phone)" --argjson b "$(device "iPhone 17" NEWER phone)" '{
        "com.apple.CoreSimulator.SimRuntime.iOS-26-2": [$a],
        "com.apple.CoreSimulator.SimRuntime.iOS-26-3-1": [$b]
    }')")
expect "of two available runtimes, the newest build is used" "id=NEWER" \
    "$(first_line "$(pick iOS "$ios_sdk_26_2" "$both_26" "$ios_26_2_index")")"

# The index is also read from a file:// URL, as DVTDownloadableIndex names it.
INDEX_ARGUMENT="file://$INDEX_FILE"
expect "the index is read from a file:// URL" "id=NEWER" \
    "$(first_line "$(pick iOS "$ios_sdk_26_2" "$both_26" "$ios_26_2_index")")"
# But not from the server, where it could change after the runner was prepared.
INDEX_ARGUMENT="https://devimages-cdn.apple.com/downloads/xcode/simulators/index2.dvtdownloadableindex"
result=$(pick iOS "$ios_sdk_26_2" "$both_26" "$ios_26_2_index")
expect "a remote index fails" "1" "$(last_line "$result")"
expect_contains "the failure says only a local index is read" "which is not a local file" "$(cat "$PICK_LOG")"
unset INDEX_ARGUMENT

# Build versions compare as Xcode compares them: the minor number as a number, and a
# build with a minor letter after the same one without.
compared_index=$(array "$(mapping iphoneos27.0 24A430 24A99)" "$(mapping iphoneos27.0 24A430 24A100)")
compared=$(simctl \
    "$(array "$(runtime iOS 27.0 24A99)" "$(runtime iOS 27.0.1 24A100)")" \
    "$(jq -n --argjson a "$(device "iPhone 17" NINETY_NINE phone)" --argjson b "$(device "iPhone 17" HUNDRED phone)" '{
        "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [$a],
        "com.apple.CoreSimulator.SimRuntime.iOS-27-0-1": [$b]
    }')")
ios_sdk_27=$(xcode_sdks iphoneos iphonesimulator 27.0 24A430)
expect "build minor numbers compare by number, not by text" "id=HUNDRED" \
    "$(first_line "$(pick iOS "$ios_sdk_27" "$compared" "$compared_index")")"
lettered=$(jq '.runtimes[1].buildversion = "24A99a"' <<<"$compared")
expect "a build with a minor letter is newer than the same one without" "id=HUNDRED" \
    "$(first_line "$(pick iOS "$ios_sdk_27" "$lettered" \
        "$(array "$(mapping iphoneos27.0 24A430 24A99)" "$(mapping iphoneos27.0 24A430 24A99a)")")")"

# A device can ship with a runtime of its own, which the index maps the SDK to beside
# the general one, but marks the general one preferred. Seen on CI as iOS-27-2
# (24B8117) and iOS-27-2-iPhone19-4 (24B91016s), where the pick changed between
# runners with the order simctl listed them in. The preferred one is used, though
# the other is newer, in either order.
ios_sdk_27_2=$(xcode_sdks iphoneos iphonesimulator 27.2 24B8118)
ios_27_2_index=$(array "$(mapping iphoneos27.2 24B8118 24B8117 preferred)" \
    "$(mapping iphoneos27.2 24B8118 24B91016s)")
device_specific_27_2=$(jq '. + {identifier: (.identifier + "-iPhone19-4")}' <<<"$(runtime iOS 27.2 24B91016s)")
two_runtimes_27_2=$(simctl \
    "$(array "$(runtime iOS 27.2 24B8117)" "$device_specific_27_2")" \
    "$(jq -n --argjson a "$(device "iPhone 18 Pro" GENERAL phone 27.0)" \
        --argjson b "$(device "iPhone Duo" SPECIFIC phone 27.2)" '{
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [$a],
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4": [$b]
    }')")
expect "a preferred runtime is used over a newer available one" "id=GENERAL" \
    "$(first_line "$(pick iOS "$ios_sdk_27_2" "$two_runtimes_27_2" "$ios_27_2_index")")"
expect_contains "the pick says the runtime is preferred" "(build 24B8118; preferred in the simulator index)" \
    "$(cat "$PICK_LOG")"
expect "the preferred runtime does not depend on the order simctl lists runtimes in" "id=GENERAL" \
    "$(first_line "$(pick iOS "$ios_sdk_27_2" "$(jq '.runtimes |= reverse' <<<"$two_runtimes_27_2")" \
        "$ios_27_2_index")")"

# An SDK can be mapped to an older runtime, too: a 27.1 SDK made for one device
# prefers the 27.0 runtime, and not the 27.2 one that is also installed.
ios_sdk_27_1=$(xcode_sdks iphoneos iphonesimulator 27.1 24A94232)
older_index=$(array "$(mapping iphoneos27.1 24A94232 24A434 preferred)" "$(mapping iphoneos27.1 24A94232 24A94232)")
older=$(simctl \
    "$(array "$(runtime iOS 27.0 24A434)" "$(runtime iOS 27.2 24B8117)")" \
    "$(jq -n --argjson a "$(device "iPhone 18" OLDER phone)" --argjson b "$(device "iPhone 18 Pro" NEWER phone)" '{
        "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [$a],
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [$b]
    }')")
expect "an SDK the index maps to an older runtime uses that runtime" "id=OLDER" \
    "$(first_line "$(pick iOS "$ios_sdk_27_1" "$older" "$older_index")")"

# A deprecated runtime is used only when no preferred or available one is
# installed, and an unavailable one never is.
deprecated_index=$(array "$(mapping iphoneos26.4 23E237 23E244 deprecated)" \
    "$(mapping iphoneos26.4 23E237 23E254a unavailable)")
ios_sdk_26_4=$(xcode_sdks iphoneos iphonesimulator 26.4 23E237)
deprecated=$(simctl \
    "$(array "$(runtime iOS 26.4 23E244)" "$(runtime iOS 26.4.1 23E254a)")" \
    "$(jq -n --argjson a "$(device "iPhone 17" DEPRECATED phone)" --argjson b "$(device "iPhone 17" UNAVAILABLE phone)" '{
        "com.apple.CoreSimulator.SimRuntime.iOS-26-4": [$a],
        "com.apple.CoreSimulator.SimRuntime.iOS-26-4-1": [$b]
    }')")
expect "a deprecated runtime is used over a newer unavailable one" "id=DEPRECATED" \
    "$(first_line "$(pick iOS "$ios_sdk_26_4" "$deprecated" "$deprecated_index")")"
unavailable_only=$(jq '.runtimes |= map(select(.buildversion == "23E254a"))' <<<"$deprecated")
expect "a runtime the index marks unavailable is never used" "1" \
    "$(last_line "$(pick iOS "$ios_sdk_26_4" "$unavailable_only" "$deprecated_index")")"

# For an SDK build the index has no usable mapping for, such as one newer than the
# index, Xcode uses the runtime of the same build, or else the nearest build with the
# same major number and letter, a minor number at most 20 away.
ios_sdk_27_3=$(xcode_sdks iphoneos iphonesimulator 27.3 24C60)
unmapped=$(simctl \
    "$(array "$(runtime iOS 27.3 24C60)" "$(runtime iOS 27.3.1 24C64)" "$(runtime iOS 27.3.2 24C70)")" \
    "$(jq -n --argjson a "$(device "iPhone 18" SAME phone)" --argjson b "$(device "iPhone 18" NEAR phone)" \
        --argjson c "$(device "iPhone 18" FAR phone)" '{
        "com.apple.CoreSimulator.SimRuntime.iOS-27-3": [$a],
        "com.apple.CoreSimulator.SimRuntime.iOS-27-3-1": [$b],
        "com.apple.CoreSimulator.SimRuntime.iOS-27-3-2": [$c]
    }')")
expect "without a mapping, the runtime of the SDK's own build is used" "id=SAME" \
    "$(first_line "$(pick iOS "$ios_sdk_27_3" "$unmapped")")"
expect_contains "the pick says the SDK is not in the index" \
    "(build 24C60; not in the simulator index, so the same or a nearby build)" "$(cat "$PICK_LOG")"
no_same=$(jq '.runtimes |= map(select(.buildversion != "24C60"))' <<<"$unmapped")
expect "without a mapping or the same build, the nearest build is used" "id=NEAR" \
    "$(first_line "$(pick iOS "$ios_sdk_27_3" "$no_same")")"
far_only=$(jq '.runtimes = [.runtimes[2] | .buildversion = "24C81"]' <<<"$unmapped")
expect "a build more than 20 minor numbers away is not used" "1" \
    "$(last_line "$(pick iOS "$ios_sdk_27_3" "$far_only")")"
other_letter=$(jq '.runtimes = [.runtimes[2] | .buildversion = "24D1"]' <<<"$unmapped")
result=$(pick iOS "$ios_sdk_27_3" "$other_letter")
expect "a build with another major letter is not used" "1" "$(last_line "$result")"
expect_contains "the failure says the index has nothing for the build" \
    "The simulator index has no mappings for that build" "$(cat "$PICK_LOG")"

# With a usable mapping, only what the index names is used: a nearby build that
# isn't mapped could be another beta's.
nearby_only=$(jq '.runtimes = [.runtimes[0] | .buildversion = "23C58"]' <<<"$both_26")
expect "with a mapping for the SDK, an unmapped nearby build is not used" "1" \
    "$(last_line "$(pick iOS "$ios_sdk_26_2" "$nearby_only" "$ios_26_2_index")")"

# A mapping applies only to its own platform, though another's SDK has the same build.
expect "a mapping for another platform is not used" "1" \
    "$(last_line "$(pick iOS "$ios_sdk_26_2" "$redirected" "$(array "$(mapping watchos26.2 23C57 23D8133)")")")"

# The index files a simulator SDK's mappings under the device SDK's canonical name,
# so one filed under another version of the platform is not this SDK's.
expect "a mapping filed under another SDK version is not used" "1" \
    "$(last_line "$(pick iOS "$ios_sdk_26_2" "$redirected" "$(array "$(mapping iphoneos26.3 23C57 23D8133)")")")"

# Without the device SDK beside the simulator one, there is no name to look the
# mappings up by.
result=$(pick iOS "$(jq 'map(select(.platform == "iphonesimulator"))' <<<"$ios_sdk_26_2")" "$redirected" \
    "$ios_26_2_index")
expect "a simulator SDK without its device SDK fails" "1" "$(last_line "$result")"
expect_contains "the failure names the missing SDK" \
    "the selected Xcode has no iphoneos SDK beside its iphonesimulator26.2 SDK" "$(cat "$PICK_LOG")"

# Several runtimes can share a build. The one supporting the most device types is
# used, and without supportedDeviceTypes the first identifier, in either order.
general=$(jq '. + {supportedDeviceTypes: [{name: "iPhone 18 Pro"}, {name: "iPad (A16)"}]}' \
    <<<"$(runtime iOS 27.2 24B8117)")
specific=$(jq '. + {identifier: (.identifier + "-iPhone19-4"), supportedDeviceTypes: [{name: "iPhone Duo"}]}' \
    <<<"$(runtime iOS 27.2 24B8117)")
same_build=$(jq --argjson runtimes "$(array "$specific" "$general")" '.runtimes = $runtimes' <<<"$two_runtimes_27_2")
expect "of two runtimes with one build, the one supporting the most device types is used" "id=GENERAL" \
    "$(first_line "$(pick iOS "$ios_sdk_27_2" "$same_build" "$ios_27_2_index")")"
expect "and that does not depend on the order" "id=GENERAL" \
    "$(first_line "$(pick iOS "$ios_sdk_27_2" "$(jq '.runtimes |= reverse' <<<"$same_build")" "$ios_27_2_index")")"
no_supported_types=$(jq '.runtimes |= map(del(.supportedDeviceTypes))' <<<"$same_build")
expect "without supported device types the first identifier is used" "id=GENERAL" \
    "$(first_line "$(pick iOS "$ios_sdk_27_2" "$no_supported_types" "$ios_27_2_index")")"
expect "and that does not depend on the order either" "id=GENERAL" \
    "$(first_line "$(pick iOS "$ios_sdk_27_2" "$(jq '.runtimes |= reverse' <<<"$no_supported_types")" \
        "$ios_27_2_index")")"

# The device is the newest model, the one needing the newest OS, whatever order
# simctl lists them in, so the same runner always gives the same one. SE 3 sorts
# first by name but is older; Series 12 and Ultra 4 both need watchOS 27.0, and the
# tie goes to the name. A newer device that is unavailable is passed over.
unordered=$(simctl \
    "$(array "$(runtime watchOS 27.0 24R101)")" \
    "$(jq -n --argjson s "$(device "Apple Watch Series 12 (46mm)" S12 watch 27.0)" \
        --argjson a "$(device "Grandfather Clock (Unplugged)" CLOCK watch 27.1 false)" \
        --argjson se "$(device "Apple Watch SE 3 (40mm)" SE3 watch 26.0)" \
        --argjson u "$(device "Apple Watch Ultra 4 (49mm)" U4 watch 27.0)" '{
        "com.apple.CoreSimulator.SimRuntime.watchOS-27-0": [$s, $a, $u, $se]
    }')")
expect "the newest available model is picked, a tie going to the name" "id=S12" \
    "$(first_line "$(pick watchOS "$watch_sdk_27" "$unordered" "$watch_index")")"
reordered=$(jq '.devices[] |= reverse' <<<"$unordered")
expect "the pick does not depend on the order simctl lists devices in" "id=S12" \
    "$(first_line "$(pick watchOS "$watch_sdk_27" "$reordered" "$watch_index")")"

# A device type with no minRuntimeVersion sorts as the oldest, so without any the
# pick is the first by name.
no_minimums=$(jq '.devicetypes |= map(del(.minRuntimeVersion))' <<<"$unordered")
expect "without minimum OS versions the first by name is picked" "id=SE3" \
    "$(first_line "$(pick watchOS "$watch_sdk_27" "$no_minimums" "$watch_index")")"

# An unavailable runtime is skipped, even when it matches, and is not offered as
# one of the runtimes there are.
skipped_runtimes=$(jq '.runtimes[0].isAvailable = false' <<<"$unordered")
result=$(pick watchOS "$watch_sdk_27" "$skipped_runtimes" "$watch_index")
expect "an unavailable runtime is not used" "1" "$(last_line "$result")"
expect_contains "an unavailable runtime is not listed as installed" \
    "The installed watchOS runtimes are: none." "$(cat "$PICK_LOG")"

# iOS tests only on an iPhone, though the runtime also runs iPads, here a newer
# one that sorts first by name as well. Without an iPhone there is nothing to pick.
iphone_and_ipad=$(simctl \
    "$(array "$(runtime iOS 27.0 24A430)")" \
    "$(jq -n --argjson pad "$(device "iPad (A16)" PAD pad 27.0)" \
        --argjson phone "$(device "iPhone Air" PHONE phone 26.0)" '{
        "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [$pad, $phone]
    }')")
expect "iOS takes an iPhone over a newer iPad" "id=PHONE" \
    "$(first_line "$(pick iOS "$ios_sdk_27" "$iphone_and_ipad")")"
ipad_only=$(jq '.devices[] |= map(select(.udid == "PAD"))' <<<"$iphone_and_ipad")
result=$(pick iOS "$ios_sdk_27" "$ipad_only")
expect "iOS with no iPhone fails rather than taking an iPad" "1" "$(last_line "$result")"
expect_contains "the failure names the family it looked for" \
    "the iOS 27.0 simulator runtime has no available iPhone devices to test iOS on" "$(cat "$PICK_LOG")"

# visionOS is xrsimulator to xcodebuild, xros to the index, and xrOS to
# CoreSimulator.
vision=$(simctl \
    "$(array "$(runtime xrOS 27.0 24N101)")" \
    "$(jq -n --argjson a "$(device "Apple Vision Pro" AVP vision)" '{
        "com.apple.CoreSimulator.SimRuntime.xrOS-27-0": [$a]
    }')")
expect "visionOS is matched through the xrsimulator SDK, the xros index and the xrOS runtime" \
    "id=AVP,variant=xrsimulator" \
    "$(first_line "$(pick visionOS "$(xcode_sdks xros xrsimulator 27.0 24N99)" "$vision" \
        "$(array "$(mapping xros27.0 24N99 24N101)")")")"

# tvOS, for the last of the mappings, with a device of another family on the runtime
# that's newer and sorts first by name, but is never picked.
tv=$(simctl \
    "$(array "$(runtime tvOS 27.0 24J101)")" \
    "$(jq -n --argjson a "$(device "Apple TV 4K (3rd generation)" ATV tv 16.1)" \
        --argjson duck "$(device "A Rubber Duck Who Thinks It's a TV" DUCK "Rubber Duck" 27.0)" '{
        "com.apple.CoreSimulator.SimRuntime.tvOS-27-0": [$duck, $a]
    }')")
expect "tvOS takes an Apple TV, through the appletvsimulator SDK and the appletvos index" "id=ATV" \
    "$(first_line "$(pick tvOS "$(xcode_sdks appletvos appletvsimulator 27.0 24J99)" "$tv" \
        "$(array "$(mapping appletvos27.0 24J99 24J101)")")")"

# A runtime with no devices created for it has nothing to test on.
no_devices=$(simctl "$(array "$(runtime watchOS 27.0 24R101)")" '{}')
result=$(pick watchOS "$watch_sdk_27" "$no_devices" "$watch_index")
expect "a runtime with no devices fails" "1" "$(last_line "$result")"
expect_contains "the failure names the runtime" \
    "the watchOS 27.0 simulator runtime has no available Apple Watch devices" "$(cat "$PICK_LOG")"

# An SDK without a build has nothing to look up in the index.
no_build=$(jq 'map(del(.productBuildVersion))' <<<"$watch_sdk_27")
result=$(pick watchOS "$no_build" "$unordered" "$watch_index")
expect "an SDK without a build fails" "1" "$(last_line "$result")"
expect_contains "the failure names the SDK" "the selected Xcode's watchsimulator27.0 SDK has no productBuildVersion" \
    "$(cat "$PICK_LOG")"

# An Xcode without the platform's simulator SDK has nothing to match a runtime to.
result=$(pick tvOS "$watch_sdk_27" "$tv")
expect "an Xcode with no simulator SDK for the platform fails" "1" "$(last_line "$result")"
expect_contains "the failure lists the SDKs the Xcode has" \
    "has no appletvsimulator SDK to test tvOS on. Its SDKs: watchos27.0, watchsimulator27.0." \
    "$(cat "$PICK_LOG")"

# macOS and Catalyst test on the runner itself, so there is no simulator to pick.
result=$(pick macOS "$watch_sdk_27" "$tv")
expect "a platform without a simulator fails" "1" "$(last_line "$result")"
expect_contains "the failure names the platform" "no simulator to pick for platform 'macOS'" "$(cat "$PICK_LOG")"

echo
if [[ "$failures" -eq 0 ]]; then
    echo "All simulator pick tests passed."
    exit 0
fi
echo "$failures simulator pick test(s) failed."
exit 1
