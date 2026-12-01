#!/bin/bash
##===----------------------------------------------------------------------===##
##
## This source file is part of the Swift.org open source project
##
## Copyright (c) 2025 Apple Inc. and the Swift project authors
## Licensed under Apache License v2.0 with Runtime Library Exception
##
## See https://swift.org/LICENSE.txt for license information
## See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
##
##===----------------------------------------------------------------------===##

set -euo pipefail

log() { printf -- "** %s\n" "$*" >&2; }
error() { printf -- "** ERROR: %s\n" "$*" >&2; }
fatal() { error "$@"; exit 1; }

# Retry configuration
CURL_MAX_RETRIES=5
CURL_RETRY_DELAY=5
CURL_TIMEOUT=300

SDK_INSTALL_MAX_RETRIES=5
SDK_INSTALL_INITIAL_RETRY_DELAY=10

curl_with_retry() {
    local attempt=1
    local exit_code=0

    while [ $attempt -le $CURL_MAX_RETRIES ]; do
        if [ $attempt -gt 1 ]; then
            log "Retry attempt $attempt of $CURL_MAX_RETRIES after ${CURL_RETRY_DELAY}s delay..."
            sleep $CURL_RETRY_DELAY
        fi

        # Run curl with connection timeout and max time limits
        if curl --connect-timeout 30 --max-time $CURL_TIMEOUT --retry 3 --retry-delay 2 --retry-max-time 60 "$@"; then
            return 0
        else
            exit_code=$?
            log "curl failed with exit code $exit_code on attempt $attempt"
        fi

        attempt=$((attempt + 1))
    done

    error "curl failed after $CURL_MAX_RETRIES attempts"
    return $exit_code
}

swift_sdk_install_with_retry() {
    local swift_executable="$1"
    local sdk_url="$2"
    local checksum="$3"
    local sdk_type="$4"

    local attempt=1
    local retry_delay=$SDK_INSTALL_INITIAL_RETRY_DELAY

    # Extract SDK name from URL for checking if already installed
    local sdk_filename
    sdk_filename=$(basename "$sdk_url")
    local sdk_name="${sdk_filename%.artifactbundle.tar.gz}"

    while [ $attempt -le $SDK_INSTALL_MAX_RETRIES ]; do
        if [ $attempt -gt 1 ]; then
            log "Retry attempt $attempt of $SDK_INSTALL_MAX_RETRIES for ${sdk_type} SDK installation after ${retry_delay}s delay..."

            # Before retrying, check if SDK was partially installed and remove it
            log "Checking for partially installed SDK..."
            if "$swift_executable" sdk list 2>/dev/null | grep -q "^${sdk_name}"; then
                log "Found partially installed SDK, attempting to remove it..."
                if "$swift_executable" sdk remove "$sdk_name" 2>/dev/null; then
                    log "Successfully removed partially installed SDK"
                else
                    log "Warning: Failed to remove partially installed SDK, continuing anyway..."
                fi
            fi

            sleep $retry_delay
        fi

        log "Attempt $attempt: Installing ${sdk_type} SDK from ${sdk_url}"

        if "$swift_executable" sdk install "$sdk_url" --checksum "$checksum"; then
            log "✅ ${sdk_type} SDK installed successfully"
            return 0
        else
            local exit_code=$?
            log "swift sdk install failed with exit code $exit_code on attempt $attempt"

            # Exponential backoff: double the delay each time
            retry_delay=$((retry_delay * 2))
        fi

        attempt=$((attempt + 1))
    done

    error "${sdk_type} SDK installation failed after $SDK_INSTALL_MAX_RETRIES attempts"
    return 1
}

# Parse command line options
INSTALL_ANDROID=false
INSTALL_STATIC_LINUX=false
INSTALL_WASM=false
BUILD_EMBEDDED_WASM=false
SWIFT_VERSION_INPUT=""
SWIFT_BUILD_FLAGS=""
SWIFT_BUILD_COMMAND="swift build"
ANDROID_SDK_TRIPLES=()

while [[ $# -gt 0 ]]; do
    case $1 in
        --android)
            INSTALL_ANDROID=true
            shift
            ;;
        --android-ndk-version=*)
            ANDROID_NDK_VERSION="${1#*=}"
            shift
            ;;
        --android-sdk-triple=*)
            ANDROID_SDK_TRIPLES+=("${1#*=}")
            shift
            ;;
        --static)
            INSTALL_STATIC_LINUX=true
            shift
            ;;
        --wasm)
            INSTALL_WASM=true
            shift
            ;;
        --embedded-wasm)
            INSTALL_WASM=true
            BUILD_EMBEDDED_WASM=true
            shift
            ;;
        --flags=*)
            SWIFT_BUILD_FLAGS="${1#*=}"
            shift
            ;;
        --build-command=*)
            SWIFT_BUILD_COMMAND="${1#*=}"
            shift
            ;;
        -*)
            fatal "Unknown option: $1"
            ;;
        *)
            if [[ -z "$SWIFT_VERSION_INPUT" ]]; then
                SWIFT_VERSION_INPUT="$1"
            else
                fatal "Multiple Swift versions specified: $SWIFT_VERSION_INPUT and $1"
            fi
            shift
            ;;
    esac
done

# Validate arguments
if [[ -z "$SWIFT_VERSION_INPUT" ]]; then
    fatal "Usage: $0 [--android] [--static] [--wasm] [--flags=\"<build-flags>\"] [--build-command=\"<build-command>\"] <swift-version>"
fi

if [[ "$INSTALL_ANDROID" == false && "$INSTALL_STATIC_LINUX" == false && "$INSTALL_WASM" == false ]]; then
    fatal "At least one of --android or --static or --wasm must be specified"
fi

# The Android build loops over the triples, so an empty list installs the Swift SDK and
# the NDK, builds nothing and still exits 0. An empty entry is worse: it reaches the
# compiler as a --swift-sdk with nothing after it. A caller joining a JSON array into
# the argument writes one whenever the array is empty.
if [[ "$INSTALL_ANDROID" == true ]]; then
    if [[ ${#ANDROID_SDK_TRIPLES[@]} -eq 0 ]]; then
        fatal "At least one --android-sdk-triple=<triple> must be specified with --android"
    fi

    for android_sdk_triple in "${ANDROID_SDK_TRIPLES[@]}"; do
        if [[ -z "${android_sdk_triple//[[:space:]]/}" ]]; then
            fatal "--android-sdk-triple was given a blank value; each one must name a triple, e.g. aarch64-unknown-linux-android24"
        fi
    done
fi

log "Requested Swift version: $SWIFT_VERSION_INPUT"
log "Install Android Swift SDK: $INSTALL_ANDROID"
log "Install Static Linux Swift SDK: $INSTALL_STATIC_LINUX"
log "Install Wasm Swift SDK: $INSTALL_WASM"
if [[ -n "$SWIFT_BUILD_FLAGS" ]]; then
    log "Additional build flags: $SWIFT_BUILD_FLAGS"
fi

install_package() {
    # Detect package manager
    if command -v apt >/dev/null 2>&1; then
        INSTALL_PACKAGE_COMMAND="apt update -q && apt install -yq"
    elif command -v dnf >/dev/null 2>&1; then
        INSTALL_PACKAGE_COMMAND="dnf install -y"
    elif command -v yum >/dev/null 2>&1; then
        INSTALL_PACKAGE_COMMAND="yum install -y"
    else
        fatal "No supported package manager found"
    fi
    eval "$INSTALL_PACKAGE_COMMAND $1"
}

# Install dependencies
command -v curl >/dev/null || install_package curl
command -v jq >/dev/null || install_package jq

SWIFT_API_INSTALL_ROOT="https://www.swift.org/api/v1/install"

# Transforms a minor Swift release version into its latest patch version
# and gets the checksum for the patch version's Android, Static Linux, or Wasm Swift SDK.
#
# $1 (string): A minor Swift version, e.g. "6.1"
# Output: A string of the form "<patch-version>|<android-checksum>|<static-checksum>|<static-version>|<wasm-checksum>
find_latest_swift_version() {
    local minor_version="$1"

    log "Finding latest patch version for Swift ${minor_version}"
    log "Fetching releases from swift.org API..."

    local releases_json
    releases_json=$(curl_with_retry -fsSL "${SWIFT_API_INSTALL_ROOT}/releases.json") || fatal "Failed to fetch Swift releases"

    # Find all releases that start with the minor version (e.g, "6.1")
    # Sort them and get the latest one
    local latest_version
    latest_version=$(echo "$releases_json" | jq -r --arg minor "$minor_version" '
        .[]
        | select(.name | startswith($minor))
        | .name
    ' | sort -V | tail -n1)

    if [[ -z "$latest_version" ]]; then
        fatal "No Swift release found for version $minor_version"
    fi

    log "Found latest patch version: $latest_version"

    local android_sdk_checksum=""
    if [[ "$INSTALL_ANDROID" == true ]]; then
        android_sdk_checksum=$(echo "$releases_json" | jq -r --arg version "$latest_version" '
            .[]
            | select(.name == $version)
            | .platforms[]
            | select(.platform == "android-sdk")
            | .checksum
        ')

        if [[ -z "$android_sdk_checksum" ]]; then
            fatal "No Android Swift SDK checksum found for Swift $latest_version"
        fi

        log "Found Android Swift SDK checksum: ${android_sdk_checksum:0:12}..."
    fi

    local static_linux_sdk_checksum=""
    local static_linux_sdk_version=""
    if [[ "$INSTALL_STATIC_LINUX" == true ]]; then
        static_linux_sdk_checksum=$(echo "$releases_json" | jq -r --arg version "$latest_version" '
            .[]
            | select(.name == $version)
            | .platforms[]
            | select(.platform == "static-sdk")
            | .checksum
        ')

        if [[ -z "$static_linux_sdk_checksum" ]]; then
            fatal "No Static Linux Swift SDK checksum found for Swift $latest_version"
        fi

        log "Found Static Linux Swift SDK checksum: ${static_linux_sdk_checksum:0:12}..."

        static_linux_sdk_version=$(echo "$releases_json" | jq -r --arg version "$latest_version" '
            .[]
            | select(.name == $version)
            | .platforms[]
            | select(.platform == "static-sdk")
            | .version
        ')

        if [[ -z "$static_linux_sdk_version" ]]; then
            fatal "No Static Linux Swift SDK version found for Swift $latest_version"
        fi

        log "Found Static Linux Swift SDK version: ${static_linux_sdk_version}"
    fi

    local wasm_sdk_checksum=""
    if [[ "$INSTALL_WASM" == true ]]; then
        wasm_sdk_checksum=$(echo "$releases_json" | jq -r --arg version "$latest_version" '
            .[]
            | select(.name == $version)
            | .platforms[]
            | select(.platform == "wasm-sdk")
            | .checksum
        ')

        if [[ -z "$wasm_sdk_checksum" ]]; then
            fatal "No Swift SDK for Wasm checksum found for Swift $latest_version"
        fi

        log "Found Swift SDK for Wasm checksum: ${wasm_sdk_checksum:0:12}..."
    fi

    echo "${latest_version}|${android_sdk_checksum}|${static_linux_sdk_checksum}|${static_linux_sdk_version}|${wasm_sdk_checksum}"
}

SWIFT_DOWNLOAD_ROOT="https://download.swift.org"

OS_NAME=""
OS_NAME_NO_DOT=""
OS_ARCH_SUFFIX=""

# Detects OS from /etc/os-release and sets global variables
#
# OS_NAME: Lowercased OS name with the version dot included, e.g. ubuntu22.04
# OS_NAME_NO_DOT: Version dot excluded, e.g. ubuntu2204
# OS_ARCH_SUFFIX: "-aarch64" for aarch64 platforms, otherwise ""
initialize_os_info() {
    if [[ -n "$OS_NAME" ]]; then
        log "Already detected OS: $OS_NAME"
        return 0
    fi

    if [[ ! -f /etc/os-release ]]; then
        fatal "Cannot detect OS: /etc/os-release not found"
    fi

    local os_id
    os_id=$(grep '^ID=' /etc/os-release | cut -d'=' -f2 | tr -d '"' | tr '[:upper:]' '[:lower:]')
    local version_id
    version_id=$(grep '^VERSION_ID=' /etc/os-release | cut -d'=' -f2 | tr -d '"')

    if [[ -z "$os_id" || -z "$version_id" ]]; then
        fatal "Could not parse OS information from /etc/os-release"
    fi

    log "✅ Detected OS from /etc/os-release: ${os_id}${version_id}"
    if [[ "$os_id" == "rhel" && "$version_id" == 9* ]]; then
        OS_NAME="ubi9"
        OS_NAME_NO_DOT="ubi9"
    elif [[ "$os_id" == "amzn" && "$version_id" == "2" ]]; then
        OS_NAME="amazonlinux2"
        OS_NAME_NO_DOT="amazonlinux2"
    elif [[ "$os_id" == "amzn" && "$version_id" == "2023" ]]; then
        OS_NAME="amazonlinux2023"
        OS_NAME_NO_DOT="amazonlinux2023"
    else
        # Ubuntu, Debian, Fedora
        OS_NAME="${os_id}${version_id}"
        OS_NAME_NO_DOT="${os_id}$(echo "$version_id" | tr -d '.')"
    fi
    log "Using OS name: $OS_NAME"

    local arch
    arch=$(uname -m)
    if [[ "$arch" == "aarch64" ]]; then
        OS_ARCH_SUFFIX="-aarch64"
        log "Detected aarch64 architecture, using suffix: $OS_ARCH_SUFFIX"
    else
        OS_ARCH_SUFFIX=""
        log "Detected $arch architecture, using no suffix"
    fi
}

# Whether the toolchain tarball for a snapshot tag has been published.
#
# $1 (string): A snapshot tag, e.g. "swift-6.2-DEVELOPMENT-SNAPSHOT-2025-07-29-a"
toolchain_is_published() {
    local snapshot_tag="$1"

    initialize_os_info

    local toolchain_url="${SWIFT_DOWNLOAD_ROOT}/${SWIFT_VERSION_BRANCH}/${OS_NAME_NO_DOT}${OS_ARCH_SUFFIX}/${snapshot_tag}/${snapshot_tag}-${OS_NAME}${OS_ARCH_SUFFIX}.tar.gz"

    local http_code
    http_code=$(curl_with_retry -sSL --head -w "%{http_code}" -o /dev/null "$toolchain_url")
    [[ "$http_code" != "404" ]]
}

# Finds the newest Android, Static Linux or Wasm Swift SDK development snapshot
# whose matching toolchain has also been published. Echoes the snapshot tag, its
# checksum and its download filename, separated by "|".
#
# An SDK has to be built by the toolchain it is used with, so both halves of a
# snapshot are needed. They are published separately and a snapshot can carry one
# without the other, so this walks the snapshots newest-first and takes the first
# complete pair rather than assuming the newest SDK has a toolchain.
#
# $1 (string): Nightly Swift version, e.g. "6.2" or "main"
# $2 (string): "android" or "static" or "wasm"
# Output: A string of the form "<snapshot>|<sdk-checksum>|<download-filename>",
# e.g. "swift-6.2-DEVELOPMENT-SNAPSHOT-2025-07-29-a|<sdk-checksum>|swift-6.2-DEVELOPMENT-SNAPSHOT-2025-07-29-a_static-linux-0.0.1.artifactbundle.tar.gz"
find_latest_sdk_snapshot() {
    local version="$1"
    local sdk_name="$2"

    log "Finding newest ${sdk_name}-sdk for Swift nightly-${version} with a matching toolchain"
    log "Fetching development snapshots from swift.org API..."

    local sdk_json
    sdk_json=$(curl_with_retry -fsSL "${SWIFT_API_INSTALL_ROOT}/dev/${version}/${sdk_name}-sdk.json") || fatal "Failed to fetch ${sdk_name}-sdk development snapshots"

    local snapshot_count
    snapshot_count=$(echo "$sdk_json" | jq 'length')
    if [[ "$snapshot_count" == "0" ]]; then
        fatal "No ${version} snapshots listed for ${sdk_name}-sdk"
    fi

    local index=0
    while [[ "$index" -lt "$snapshot_count" ]]; do
        local entry snapshot_tag checksum download
        entry=$(echo "$sdk_json" | jq -c ".[$index]")
        snapshot_tag=$(echo "$entry" | jq -r '.dir // empty')
        checksum=$(echo "$entry" | jq -r '.checksum // empty')
        download=$(echo "$entry" | jq -r '.download // empty')
        index=$((index + 1))

        if [[ -z "$snapshot_tag" || -z "$checksum" || -z "$download" ]]; then
            log "Skipping ${sdk_name}-sdk entry with incomplete metadata"
            continue
        fi

        if ! toolchain_is_published "$snapshot_tag"; then
            log "Skipping ${snapshot_tag}: the SDK is published but the matching toolchain is not"
            continue
        fi

        log "Using ${sdk_name}-sdk snapshot: $snapshot_tag"
        log "Found ${sdk_name}-sdk checksum: ${checksum:0:12}..."
        log "Found ${sdk_name}-sdk download filename: $download"
        echo "${snapshot_tag}|${checksum}|${download}"
        return 0
    done

    fatal "No ${version} ${sdk_name}-sdk snapshot has a matching toolchain for ${OS_NAME}${OS_ARCH_SUFFIX}. Checked $snapshot_count snapshot(s)."
}

SWIFT_VERSION_BRANCH=""
ANDROID_SDK_TAG=""
ANDROID_SDK_CHECKSUM=""

STATIC_LINUX_SDK_TAG=""
STATIC_LINUX_SDK_CHECKSUM=""
STATIC_LINUX_SDK_VERSION=""
STATIC_LINUX_SDK_FILENAME=""
WASM_SDK_TAG=""
WASM_SDK_CHECKSUM=""

# Parse Swift version input which may contain "nightly-"
if [[ "$SWIFT_VERSION_INPUT" == nightly-* ]]; then
    version="${SWIFT_VERSION_INPUT#nightly-}"
    if [[ "$version" == "main" ]]; then
        SWIFT_VERSION_BRANCH="development"
    else
        SWIFT_VERSION_BRANCH="swift-${version}-branch"
    fi

    if [[ "$INSTALL_ANDROID" == true ]]; then
        android_sdk_info=$(find_latest_sdk_snapshot "$version" "android")

        ANDROID_SDK_TAG=$(echo "$android_sdk_info" | cut -d'|' -f1)
        ANDROID_SDK_CHECKSUM=$(echo "$android_sdk_info" | cut -d'|' -f2)
    fi

    if [[ "$INSTALL_STATIC_LINUX" == true ]]; then
        static_linux_sdk_info=$(find_latest_sdk_snapshot "$version" "static")

        STATIC_LINUX_SDK_TAG=$(echo "$static_linux_sdk_info" | cut -d'|' -f1)
        STATIC_LINUX_SDK_CHECKSUM=$(echo "$static_linux_sdk_info" | cut -d'|' -f2)
        STATIC_LINUX_SDK_FILENAME=$(echo "$static_linux_sdk_info" | cut -d'|' -f3)
    fi

    if [[ "$INSTALL_WASM" == true ]]; then
        wasm_sdk_info=$(find_latest_sdk_snapshot "$version" "wasm")

        WASM_SDK_TAG=$(echo "$wasm_sdk_info" | cut -d'|' -f1)
        WASM_SDK_CHECKSUM=$(echo "$wasm_sdk_info" | cut -d'|' -f2)
    fi
else
    latest_version_info=$(find_latest_swift_version "$SWIFT_VERSION_INPUT")

    latest_version=$(echo "$latest_version_info" | cut -d'|' -f1)
    SWIFT_VERSION_BRANCH="swift-${latest_version}-release"

    ANDROID_SDK_TAG="swift-${latest_version}-RELEASE"
    ANDROID_SDK_CHECKSUM=$(echo "$latest_version_info" | cut -d'|' -f2)

    STATIC_LINUX_SDK_TAG="swift-${latest_version}-RELEASE"
    STATIC_LINUX_SDK_CHECKSUM=$(echo "$latest_version_info" | cut -d'|' -f3)
    STATIC_LINUX_SDK_VERSION=$(echo "$latest_version_info" | cut -d'|' -f4)
    STATIC_LINUX_SDK_FILENAME="${STATIC_LINUX_SDK_TAG}_static-linux-${STATIC_LINUX_SDK_VERSION}.artifactbundle.tar.gz"

    WASM_SDK_TAG="swift-${latest_version}-RELEASE"
    WASM_SDK_CHECKSUM=$(echo "$latest_version_info" | cut -d'|' -f5)
fi

# Validate that required Swift SDK tags are set
if [[ "$INSTALL_ANDROID" == true && -z "$ANDROID_SDK_TAG" ]]; then
    fatal "ANDROID_SDK_TAG is not set but Android Swift SDK installation was requested"
fi

if [[ "$INSTALL_STATIC_LINUX" == true && -z "$STATIC_LINUX_SDK_TAG" ]]; then
    fatal "STATIC_LINUX_SDK_TAG is not set but Static Linux Swift SDK installation was requested"
fi

if [[ "$INSTALL_WASM" == true && -z "$WASM_SDK_TAG" ]]; then
    fatal "WASM_SDK_TAG is not set but Wasm Swift SDK installation was requested"
fi

get_installed_swift_tag() {
    if ! command -v swift >/dev/null 2>&1; then
        log "Swift is not currently installed"
        echo "none"
        return 0
    fi

    # Check for /.swift_tag file
    if [[ -f "/.swift_tag" ]]; then
        local swift_tag
        swift_tag=$(tr -d '\n' < /.swift_tag | tr -d ' ')
        if [[ -n "$swift_tag" ]]; then
            log "✅ Found Swift snapshot tag in /.swift_tag: $swift_tag"
            echo "$swift_tag"
            return 0
        fi
    fi

    # Try to get release version from swift command if available
    local swift_tag
    swift_tag=$(swift --version 2>/dev/null | grep -o "(swift-.*-RELEASE)" | tr -d "()" | head -n1)
    if [[ -n "$swift_tag" ]]; then
        log "✅ Found Swift release tag via 'swift --version': $swift_tag"
        echo "$swift_tag"
        return 0
    fi

    log "Could not find tag of the installed Swift version"
    echo "none"
}


# Directory for extracted toolchains (if needed to match the SDKs)
TOOLCHAIN_DIR="${HOME}/.swift-toolchains"

download_and_verify() {
    local url="$1"
    local sig_url="$2"
    local output_file="$3"
    local temp_sig="${output_file}.sig"

    log "Downloading ${url}"
    curl_with_retry -fsSL "$url" -o "$output_file"

    log "Downloading signature"
    curl_with_retry -fsSL "$sig_url" -o "$temp_sig"

    log "Setting up GPG for verification"
    local gnupghome
    gnupghome="$(mktemp -d)"
    export GNUPGHOME="$gnupghome"
    curl_with_retry -fSsL https://swift.org/keys/all-keys.asc | zcat -f | gpg --import - >/dev/null 2>&1

    log "Verifying signature"
    if gpg --batch --verify "$temp_sig" "$output_file" >/dev/null 2>&1; then
        log "✅ Signature verification successful"
    else
        fatal "Signature verification failed"
    fi

    rm -rf "$GNUPGHOME" "$temp_sig"
}

# Downloads and extracts the Swift toolchain for the given snapshot tag
#
# $1 (string): A snapshot tag, e.g. "swift-6.2-DEVELOPMENT-SNAPSHOT-2025-07-29-a"
# Output: Path to the installed swift executable
download_and_extract_toolchain() {
    local snapshot_tag="$1"

    log "Downloading Swift toolchain: $snapshot_tag"

    # "https://download.swift.org/swift-6.2-branch/ubuntu2204/swift-6.2-DEVELOPMENT-SNAPSHOT-2025-07-29-a"
    local snapshot_root="${SWIFT_DOWNLOAD_ROOT}/${SWIFT_VERSION_BRANCH}/${OS_NAME_NO_DOT}${OS_ARCH_SUFFIX}/${snapshot_tag}"

    # "swift-6.2-DEVELOPMENT-SNAPSHOT-2025-07-29-a-ubuntu22.04.tar.gz"
    # "swift-6.2-DEVELOPMENT-SNAPSHOT-2025-07-29-a-ubuntu22.04.tar.gz.sig"
    local toolchain_filename="${snapshot_tag}-${OS_NAME}${OS_ARCH_SUFFIX}.tar.gz"
    local toolchain_sig_filename="${toolchain_filename}.sig"

    local toolchain_url="${snapshot_root}/${toolchain_filename}"
    local toolchain_sig_url="${snapshot_root}/${toolchain_sig_filename}"

    # A 404 means no toolchain to fetch: a nightly withdrawn since the snapshot
    # search, or a release whose derived tag was never published for this OS.
    local http_code
    http_code=$(curl_with_retry -sSL --head -w "%{http_code}" -o /dev/null "$toolchain_url")
    if [[ "$http_code" == "404" ]]; then
        fatal "Toolchain not found: ${toolchain_filename}"
    fi

    # Create toolchain directory
    mkdir -p "$TOOLCHAIN_DIR"
    local toolchain_path="${TOOLCHAIN_DIR}/${snapshot_tag}"

    # Check if toolchain already exists
    if [[ -d "$toolchain_path" && -f "${toolchain_path}/usr/bin/swift" ]]; then
        log "✅ Toolchain already exists at: $toolchain_path"
        echo "$toolchain_path/usr/bin/swift"
        return 0
    fi

    # Create temporary directory
    local temp_dir
    temp_dir=$(mktemp -d)
    local toolchain_file="${temp_dir}/swift_toolchain.tar.gz"

    # Download and verify toolchain
    download_and_verify "$toolchain_url" "$toolchain_sig_url" "$toolchain_file"

    log "Extracting toolchain to: $toolchain_path"
    mkdir -p "$toolchain_path"
    tar -xzf "$toolchain_file" --directory "$toolchain_path" --strip-components=1

    # Clean up
    rm -rf "$temp_dir"

    local swift_executable="${toolchain_path}/usr/bin/swift"
    if [[ -f "$swift_executable" ]]; then
        log "✅ Swift toolchain extracted successfully"
        echo "$swift_executable"
    else
        fatal "Swift executable not found at expected path: $swift_executable"
    fi
}

INSTALLED_SWIFT_TAG=$(get_installed_swift_tag)
SWIFT_EXECUTABLE_FOR_ANDROID_SDK=""
SWIFT_EXECUTABLE_FOR_STATIC_LINUX_SDK=""
SWIFT_EXECUTABLE_FOR_WASM_SDK=""

if [[ "$INSTALL_ANDROID" == true ]]; then
    if [[ "$INSTALLED_SWIFT_TAG" == "$ANDROID_SDK_TAG" ]]; then
        log "Current toolchain matches Android Swift SDK snapshot: $ANDROID_SDK_TAG"
        SWIFT_EXECUTABLE_FOR_ANDROID_SDK="swift"
    else
        log "Installing Swift toolchain to match Android Swift SDK snapshot: $ANDROID_SDK_TAG"
        initialize_os_info
        SWIFT_EXECUTABLE_FOR_ANDROID_SDK=$(download_and_extract_toolchain "$ANDROID_SDK_TAG")
    fi

    # Export the resolved Android SDK tag so subsequent workflow steps
    # (e.g. android-emulator-tests.sh) pick the same SDK we just installed
    # rather than guessing via 'find ... | tail -n 1'
    if [[ -n "${GITHUB_ENV:-}" ]]; then
        {
            echo "SWIFT_EXECUTABLE_FOR_ANDROID_SDK=${SWIFT_EXECUTABLE_FOR_ANDROID_SDK}"
            echo "SWIFT_ANDROID_SDK_TAG=${ANDROID_SDK_TAG}"
            echo "SWIFT_ANDROID_SDK_BUNDLE=${ANDROID_SDK_TAG}_android.artifactbundle"
        } >> "$GITHUB_ENV"
    fi
fi

if [[ "$INSTALL_STATIC_LINUX" == true ]]; then
    if [[ "$INSTALLED_SWIFT_TAG" == "$STATIC_LINUX_SDK_TAG" ]]; then
        log "Current toolchain matches Static Linux Swift SDK snapshot: $STATIC_LINUX_SDK_TAG"
        SWIFT_EXECUTABLE_FOR_STATIC_LINUX_SDK="swift"
    else
        log "Installing Swift toolchain to match Static Linux Swift SDK snapshot: $STATIC_LINUX_SDK_TAG"
        initialize_os_info
        SWIFT_EXECUTABLE_FOR_STATIC_LINUX_SDK=$(download_and_extract_toolchain "$STATIC_LINUX_SDK_TAG")
    fi
fi

if [[ "$INSTALL_WASM" == true ]]; then
    if [[ "$INSTALLED_SWIFT_TAG" == "$WASM_SDK_TAG" ]]; then
        log "Current toolchain matches Wasm Swift SDK snapshot: $WASM_SDK_TAG"
        SWIFT_EXECUTABLE_FOR_WASM_SDK="swift"
    else
        log "Installing Swift toolchain to match Wasm Swift SDK snapshot: $WASM_SDK_TAG"
        initialize_os_info
        SWIFT_EXECUTABLE_FOR_WASM_SDK=$(download_and_extract_toolchain "$WASM_SDK_TAG")
    fi
fi

ANDROID_SDK_DOWNLOAD_ROOT="${SWIFT_DOWNLOAD_ROOT}/${SWIFT_VERSION_BRANCH}/android-sdk"
STATIC_LINUX_SDK_DOWNLOAD_ROOT="${SWIFT_DOWNLOAD_ROOT}/${SWIFT_VERSION_BRANCH}/static-sdk"
WASM_SDK_DOWNLOAD_ROOT="${SWIFT_DOWNLOAD_ROOT}/${SWIFT_VERSION_BRANCH}/wasm-sdk"

install_android_ndk() {
    local ndk_version="$1"
    log "Installing Android NDK: $ndk_version"
    curl_with_retry -fsSL -o ndk.zip https://dl.google.com/android/repository/android-ndk-"${ndk_version}"-"$(uname -s)".zip
    command -v unzip >/dev/null || install_package unzip
    unzip -q ndk.zip
    rm ndk.zip
    export ANDROID_NDK_HOME="${PWD}"/android-ndk-"${ndk_version}"
}

install_android_sdk() {
    # Check if the Android Swift SDK is already installed
    if "$SWIFT_EXECUTABLE_FOR_ANDROID_SDK" sdk list 2>/dev/null | grep -q "^${ANDROID_SDK_TAG}_android"; then
        log "✅ Android Swift SDK ${ANDROID_SDK_TAG} is already installed, skipping installation"
        return 0
    fi

    log "Installing Android Swift SDK: $ANDROID_SDK_TAG"

    local android_sdk_name="${ANDROID_SDK_TAG}_android"
    local android_sdk_bundle_name="${android_sdk_name}.artifactbundle"
    local android_sdk_filename="${android_sdk_bundle_name}.tar.gz"
    local sdk_url="${ANDROID_SDK_DOWNLOAD_ROOT}/${ANDROID_SDK_TAG}/${android_sdk_filename}"

    if ! swift_sdk_install_with_retry "$SWIFT_EXECUTABLE_FOR_ANDROID_SDK" "$sdk_url" "$ANDROID_SDK_CHECKSUM" "Android Swift"; then
        fatal "Failed to install Android Swift SDK"
    fi

    rm -f "${sdk_url}"

    # now setup the link to the local ANDROID_NDK_HOME, using the matched
    # toolchain so its sdk subcommand and config files agree with what we just installed
    local installed_sdk_name
    installed_sdk_name=$("$SWIFT_EXECUTABLE_FOR_ANDROID_SDK" sdk list | grep "^${ANDROID_SDK_TAG}.*android" | tail -n 1)
    if [[ -z "$installed_sdk_name" ]]; then
        fatal "Could not find newly installed Android Swift SDK matching tag ${ANDROID_SDK_TAG}"
    fi
    "$SWIFT_EXECUTABLE_FOR_ANDROID_SDK" sdk configure --show-configuration "$installed_sdk_name"

    # guess some common places where the swift-sdks file lives
    cd ~/Library/org.swift.swiftpm || cd ~/.config/swiftpm || cd ~/.local/swiftpm || cd ~/.swiftpm || cd /root/.swiftpm

    # permit the "--android-ndk" flag to override the default
    local android_ndk_version="${ANDROID_NDK_VERSION:-r27d}"
    log "Checking for Android NDK $android_ndk_version at ${ANDROID_NDK_HOME:-(unset)}"

    # Download and install the Android NDK.
    # Note that we could use the system package manager, but it is
    # named different things for different distributions
    # (e.g., "google-android-ndk-r26-installer" on Debian)
    if [[ ! -d "${ANDROID_NDK_HOME:-}" ]]; then
        install_android_ndk "$android_ndk_version"
    elif ! grep -q "Pkg.ReleaseName = ${android_ndk_version}" "${ANDROID_NDK_HOME}/source.properties"; then
        log "Android NDK $android_ndk_version did not match $(grep "Pkg.ReleaseName" "$ANDROID_NDK_HOME/source.properties")"
        # Check if the correct NDK is already cached in the same directory, as
        # it often is on GitHub runners, and use it if so
        ndk_release=$(echo "$android_ndk_version" | tr -d "[:alpha:]")
        try_ndk_path=$(find "$(dirname "${ANDROID_NDK_HOME}")" -name "${ndk_release}*" -maxdepth 1)
        if [[ -d "${try_ndk_path}" ]] && grep -q "Pkg.ReleaseName = ${android_ndk_version}" "${try_ndk_path}/source.properties"; then
            log "Found a matching Android NDK $android_ndk_version at $try_ndk_path instead"
            export ANDROID_NDK_HOME="$try_ndk_path"
        else
            install_android_ndk "$android_ndk_version"
        fi
    fi

    # run the bundled setup script with the matched toolchain in front of PATH
    # so any 'swift' it invokes resolves to the version that matches the SDK
    local toolchain_bin_dir
    toolchain_bin_dir="$(dirname "$SWIFT_EXECUTABLE_FOR_ANDROID_SDK")"
    local setup_script="./swift-sdks/${android_sdk_bundle_name}/swift-android/scripts/setup-android-sdk.sh"
    if [[ -x "$setup_script" ]]; then
        PATH="${toolchain_bin_dir}:${PATH}" "$setup_script"
    else
        log "Skipping Android SDK setup script (not found): $setup_script"
    fi
    cd -
}

install_static_linux_sdk() {
    local sdk_name="${STATIC_LINUX_SDK_FILENAME%.artifactbundle.tar.gz}"

    # Check if the Static Linux Swift SDK is already installed
    if "$SWIFT_EXECUTABLE_FOR_STATIC_LINUX_SDK" sdk list 2>/dev/null | grep -q "^${sdk_name}"; then
        log "✅ Static Linux Swift SDK ${STATIC_LINUX_SDK_TAG} is already installed, skipping installation"
        return 0
    fi

    log "Installing Static Linux Swift SDK: $STATIC_LINUX_SDK_TAG"

    local sdk_url="${STATIC_LINUX_SDK_DOWNLOAD_ROOT}/${STATIC_LINUX_SDK_TAG}/${STATIC_LINUX_SDK_FILENAME}"

    if ! swift_sdk_install_with_retry "$SWIFT_EXECUTABLE_FOR_STATIC_LINUX_SDK" "$sdk_url" "$STATIC_LINUX_SDK_CHECKSUM" "Static Linux Swift"; then
        fatal "Failed to install Static Linux Swift SDK"
    fi

    rm -f "${sdk_url}"
}

install_wasm_sdk() {
    # Check if Swift SDK for Wasm is already installed
    if "$SWIFT_EXECUTABLE_FOR_WASM_SDK" sdk list 2>/dev/null | grep -q "^${WASM_SDK_TAG}_wasm"; then
        log "✅ Swift SDK for Wasm ${WASM_SDK_TAG} is already installed, skipping installation"
        return 0
    fi

    log "Installing Swift SDK for Wasm: $WASM_SDK_TAG"

    local wasm_sdk_filename="${WASM_SDK_TAG}_wasm.artifactbundle.tar.gz"
    local sdk_url="${WASM_SDK_DOWNLOAD_ROOT}/${WASM_SDK_TAG}/${wasm_sdk_filename}"

    if ! swift_sdk_install_with_retry "$SWIFT_EXECUTABLE_FOR_WASM_SDK" "$sdk_url" "$WASM_SDK_CHECKSUM" "Swift Wasm"; then
        fatal "Failed to install Swift SDK for Wasm"
    fi

    rm -f "${sdk_url}"
}

install_sdks() {
    if [[ "$INSTALL_ANDROID" == true ]]; then
        log "Starting install of Swift ${SWIFT_VERSION_INPUT} Android Swift SDK"
        install_android_sdk
    fi

    if [[ "$INSTALL_STATIC_LINUX" == true ]]; then
        log "Starting install of Swift ${SWIFT_VERSION_INPUT} Static Linux Swift SDK"
        install_static_linux_sdk
    fi

    if [[ "$INSTALL_WASM" == true ]]; then
        log "Starting install of Swift ${SWIFT_VERSION_INPUT} Wasm Swift SDK"
        install_wasm_sdk
    fi
}

# Appends the SDK selector to a build command, unless the command already names
# one.
#
# A caller building for several triples in a loop names its own SDK. A second
# --swift-sdk would override the caller's. Worse, a YAML block scalar keeps its
# trailing newline, so the appended flag lands on a line of its own and the
# shell runs it as a command.
#
# $1 (string): The caller's build command
# $2 (string): The selector arguments to append
build_command_with_sdk() {
    local command="$1"
    local selector="$2"

    if [[ "$command" == *--swift-sdk* ]]; then
        log "Build command names its own Swift SDK; not appending: $selector"
        printf '%s' "$command"
        return 0
    fi

    printf '%s %s' "$command" "$selector"
}

# Enables compilation caching for the package in the working directory when
# SWIFT_COMPILATION_CACHE_PATH is set.
#
# $1 (string): The swift executable for the build
configure_compilation_cache() {
    if [[ -z "${SWIFT_COMPILATION_CACHE_PATH:-}" ]]; then
        return 0
    fi
    "$(dirname "${BASH_SOURCE[0]}")/matrix/configure-compilation-cache.sh" "$1"
}


build() {
    # Enable alias expansion to use a 'swift' alias for the executable path
    shopt -s expand_aliases

    if [[ "$INSTALL_ANDROID" == true ]]; then
        log "Running Swift build with Android Swift SDK"
        log "Host toolchain for Android build: ${SWIFT_EXECUTABLE_FOR_ANDROID_SDK}"
        "$SWIFT_EXECUTABLE_FOR_ANDROID_SDK" --version || true

        local sdk_name="${ANDROID_SDK_TAG}_android"

        alias swift='$SWIFT_EXECUTABLE_FOR_ANDROID_SDK'

        log "Using NDK at ${ANDROID_NDK_HOME:-(unset)}"

        configure_compilation_cache "$SWIFT_EXECUTABLE_FOR_ANDROID_SDK"

        # This can become a single invocation in the future when `swift build` supports multiple Android triples at once
        for android_sdk_triple in "${ANDROID_SDK_TRIPLES[@]}" ; do
            if [[ "$SWIFT_VERSION_INPUT" == "6.3" || "$SWIFT_VERSION_INPUT" == "nightly-6.3" ]]; then
                local build_command
                build_command=$(build_command_with_sdk "$SWIFT_BUILD_COMMAND" "--swift-sdk ${android_sdk_triple}")
            else
                local build_command
                build_command=$(build_command_with_sdk "$SWIFT_BUILD_COMMAND" "--swift-sdk ${sdk_name} --triple ${android_sdk_triple}")
                # Work around swift-build issue with ANDROID_NDK_ROOT overriding ANDROID_NDK_HOME.
                # Exporting an empty value would point the compiler at a nonexistent NDK, so an
                # unset one is a precondition failure rather than something to default.
                if [[ -z "${ANDROID_NDK_HOME:-}" ]]; then
                    fatal "ANDROID_NDK_HOME is not set, and Swift $SWIFT_VERSION_INPUT locates the NDK through it"
                fi
                export ANDROID_NDK_ROOT="${ANDROID_NDK_HOME}"
            fi
            if [[ -n "$SWIFT_BUILD_FLAGS" ]]; then
                build_command="$build_command $SWIFT_BUILD_FLAGS"
            fi

            log "Running: $build_command"

            local _swift_bin_dir
            _swift_bin_dir="$(dirname "$SWIFT_EXECUTABLE_FOR_ANDROID_SDK")"
            export PATH="$_swift_bin_dir:$PATH"

            if eval "$build_command"; then
                log "✅ Swift build with Android Swift SDK completed successfully"
            else
                fatal "Swift build with Android Swift SDK failed"
            fi
        done
    fi

    if [[ "$INSTALL_STATIC_LINUX" == true ]]; then
        log "Running Swift build with Static Linux Swift SDK"

        local arch
        local sdk_triple
        arch=$(uname -m)
        if [[ "$arch" == "aarch64" ]]; then
            sdk_triple="aarch64-swift-linux-musl"
        else
            sdk_triple="x86_64-swift-linux-musl"
        fi

        alias swift='$SWIFT_EXECUTABLE_FOR_STATIC_LINUX_SDK'
        configure_compilation_cache "$SWIFT_EXECUTABLE_FOR_STATIC_LINUX_SDK"
        local build_command
        build_command=$(build_command_with_sdk "$SWIFT_BUILD_COMMAND" "--swift-sdk $sdk_triple")
        if [[ -n "$SWIFT_BUILD_FLAGS" ]]; then
            build_command="$build_command $SWIFT_BUILD_FLAGS"
        fi

        log "Running: $build_command"

        if eval "$build_command"; then
            log "✅ Swift build with Static Linux Swift SDK completed successfully"
        else
            fatal "Swift build with Static Linux Swift SDK failed"
        fi
    fi

    if [[ "$INSTALL_WASM" == true ]]; then
        log "Running Swift build with Swift SDK for Wasm"

        if [[ "$BUILD_EMBEDDED_WASM" == true ]]; then
            local sdk_name="${WASM_SDK_TAG}_wasm-embedded"
        else
            local sdk_name="${WASM_SDK_TAG}_wasm"
        fi

        alias swift='$SWIFT_EXECUTABLE_FOR_WASM_SDK'
        configure_compilation_cache "$SWIFT_EXECUTABLE_FOR_WASM_SDK"
        local build_command
        build_command=$(build_command_with_sdk "$SWIFT_BUILD_COMMAND" "--swift-sdk $sdk_name")
        if [[ -n "$SWIFT_BUILD_FLAGS" ]]; then
            build_command="$build_command $SWIFT_BUILD_FLAGS"
        fi

        log "Running: $build_command"

        if eval "$build_command"; then
            log "✅ Swift build with Swift SDK for Wasm completed successfully"
        else
            fatal "Swift build with Swift SDK for Wasm failed"
        fi
    fi
}

main() {
    install_sdks
    build
}

main "$@"
