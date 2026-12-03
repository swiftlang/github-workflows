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

# Enables SwiftPM compilation caching for the package in the working directory.
# Fails gracefully if the current toolchain does not support compilation caching.
#
# Arguments: the command that runs swift, e.g. `xcrun swift` or
# `swiftly run swift`.
#
# Environment variables:
#   SWIFT_COMPILATION_CACHE_PATH       - Path to the compilation cache.
#   SWIFT_COMPILATION_CACHE_SIZE_LIMIT - Cache size limit.

log() { echo "** $*" >&2; }

cache_path="${SWIFT_COMPILATION_CACHE_PATH:-}"
size_limit="${SWIFT_COMPILATION_CACHE_SIZE_LIMIT:-}"

if [[ -z "$cache_path" ]]; then
    log "ERROR: SWIFT_COMPILATION_CACHE_PATH is not set"
    exit 1
fi

if [[ $# -eq 0 ]]; then
    set -- swift
fi

package_directory="$PWD"
while [[ ! -f "$package_directory/Package.swift" && "$package_directory" != "/" ]]; do
    package_directory="$(dirname "$package_directory")"
done
if [[ ! -f "$package_directory/Package.swift" ]]; then
    echo "::notice::Compilation caching was requested, but there is no Package.swift in $PWD or an ancestor. Continuing with caching disabled."
    exit 0
fi

if ! "$@" package build-cache --help >/dev/null 2>&1; then
    echo "::notice::Compilation caching was requested, but this toolchain's SwiftPM has no 'build-cache' command. Continuing with caching disabled."
    exit 0
fi

mkdir -p "$cache_path"

configure_arguments=(package build-cache configure --enable-caching --path "$cache_path")
if [[ -n "$size_limit" ]]; then
    configure_arguments+=(--size-limit "$size_limit")
fi

log "Enabling compilation caching at $cache_path"
"$@" "${configure_arguments[@]}"
"$@" package build-cache get-configuration
