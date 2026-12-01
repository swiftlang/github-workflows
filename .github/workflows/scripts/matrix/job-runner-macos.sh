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

# This script runs a command on macOS with a specific Xcode version, then
# optionally runs xcodebuild for additional platform targets (iOS, watchOS, etc.).
#
# Arguments:
#   $1: Xcode version (e.g. "26.2", can be empty if swift_version is set)
#   $2: Swift version (e.g. "6.2", can be empty if xcode_version is set)
#   $3: Setup command (can be empty)
#   $4: Main command to run
#   $5: JSON array or string of command arguments
#   $6: JSON string of environment variables (can be empty)
#   $7: needs_token (true/false, optional)
#
# Environment variables:
#   XCODE_TARGETS_JSON  - JSON array of xcodebuild targets to run after the main command.
#                         Each entry: {"platform": "iOS", "scheme": "...",
#                                      "build_destination": "generic/platform=ios",
#                                      "test_destination": "name=iPhone Air",
#                                      "build": true, "test": false}
#   SWIFTLY_TOOLCHAIN   - A swiftly toolchain selector (e.g. "main-snapshot"). When set,
#                         that toolchain is installed and selected under the chosen Xcode,
#                         so the command can run through `swiftly run`.
#   XCODE_DEBUG_OUTPUT  - "true" to drop -quiet from the xcodebuild target invocations.
#   XCODE_APPLICATIONS_DIRECTORY
#                       - Where the Xcode apps live. Defaults to /Applications; the
#                         tests point it at a directory holding a symlink so the
#                         script can be driven without a runner's Xcode layout.
#   SWIFT_COMPILATION_CACHE_PATH
#                       - Compilation cache path.
#   SWIFT_COMPILATION_CACHE_SIZE_LIMIT
#                       - Compilation cache size limit.

xcode_version="${1:-}"
swift_version="${2:-}"
setup_command="${3:-}"
command="$4"
command_arguments_json="${5:-}"
env_json="${6:-}"
# GITHUB_TOKEN reaches the command through the step environment, so this argument
# only holds the position in the interface.
# shellcheck disable=SC2034
needs_token="${7:-false}"
xcode_targets_json="${XCODE_TARGETS_JSON:-}"
swiftly_toolchain="${SWIFTLY_TOOLCHAIN:-}"
xcode_debug_output="${XCODE_DEBUG_OUTPUT:-false}"
xcode_applications_directory="${XCODE_APPLICATIONS_DIRECTORY:-/Applications}"

log() { echo "** $*" >&2; }

# Select Xcode.
#
# This sets DEVELOPER_DIR rather than running `xcode-select -s`, which would
# change the selection for every other job sharing the runner.
#
# "latest-beta" names whatever beta the runner currently carries, via the
# Xcode-latest.app symlink, so a workflow does not need editing each time a beta
# ships.
if [[ "$xcode_version" == "latest-beta" ]]; then
  xcode_app="${xcode_applications_directory}/Xcode-latest.app"
elif [[ -n "$xcode_version" ]]; then
  xcode_app="${xcode_applications_directory}/Xcode_${xcode_version}.app"
elif [[ -n "$swift_version" ]]; then
  xcode_app="${xcode_applications_directory}/Xcode_swift_${swift_version}.app"
else
  log "ERROR: neither xcode_version nor swift_version provided"
  exit 1
fi

if [[ ! -d "$xcode_app" ]]; then
  log "ERROR: $xcode_app not found on this runner"
  exit 1
fi

export DEVELOPER_DIR="${xcode_app}/Contents/Developer"
log "Using DEVELOPER_DIR=$DEVELOPER_DIR"

# Shell-quoted by jq and eval'd rather than read a line at a time, so a value
# containing a newline arrives whole and an empty one is still exported.
if [[ -n "$env_json" && "$env_json" != '{}' && "$env_json" != 'null' ]]; then
  env_exports=$(echo "$env_json" | jq -r 'to_entries[] | "export \(.key)=\((.value | tostring) | @sh)"')
  eval "$env_exports"
fi

# Install a swiftly-managed toolchain on top of the selected Xcode. Used to test
# nightly snapshots on macOS, where there is no Xcode for them to come from.
if [[ -n "$swiftly_toolchain" ]]; then
  swiftly_env="$HOME/.swiftly/env.sh"
  if [[ ! -f "$swiftly_env" ]]; then
    log "ERROR: swiftly is not installed on this runner ($swiftly_env not found)"
    exit 1
  fi
  # shellcheck source=/dev/null
  source "$swiftly_env"
  log "Installing swiftly toolchain: $swiftly_toolchain"
  swiftly install "$swiftly_toolchain" --use
  echo "Swiftly Swift version:"
  swiftly run swift --version
else
  echo "Swift version:"
  xcrun swift --version

  echo "Clang version:"
  xcrun clang --version
fi

command_arguments=""
if [[ -n "$command_arguments_json" && "$command_arguments_json" != "null" && "$command_arguments_json" != '[]' ]]; then
  if [[ "$command_arguments_json" =~ ^\[.*\]$ ]]; then
    # Shell-quote each argument rather than joining on a space. The command is run
    # through eval, so an argument containing whitespace would otherwise arrive as
    # several - which the schema's array type promises it will not.
    command_arguments=$(echo "$command_arguments_json" | jq -r 'map(@sh) | join(" ")')
  else
    command_arguments="$command_arguments_json"
  fi
fi

# The setup command and the command run in one shell, so a `cd` in setup carries
# into the command. That is how a caller reaches a package below the repository
# root, and Linux and Windows both behave this way.
#
# The xcodebuild targets below need that directory too, so capture the directory
# that the setup command leaves us in into a file and then read it into a variable.
# We then cd into that path before running the xcodebuild commands below.
full_command="$command $command_arguments"
shell_script=""
if [[ -n "$setup_command" ]]; then
  setup_directory_file=$(mktemp)
  log "Running setup command"
  shell_script+="$setup_command"$'\n'"pwd >$(printf '%q' "$setup_directory_file")"$'\n'
fi

# Compilation caching is configured after the setup command to ensure it applies to the package
# the setup command `cd`-ed into, if any.
if [[ -n "${SWIFT_COMPILATION_CACHE_PATH:-}" ]]; then
  compilation_cache_helper="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/configure-compilation-cache.sh"
  if [[ -n "$swiftly_toolchain" ]]; then
    compilation_cache_swift="swiftly run swift"
  else
    compilation_cache_swift="xcrun swift"
  fi
  shell_script+="$(printf '%q' "$compilation_cache_helper") $compilation_cache_swift"$'\n'
fi

log "Executing command: $full_command"
bash -ec "$shell_script$full_command"
if [[ -n "$setup_command" ]]; then
  setup_directory=$(cat "$setup_directory_file")
  rm -f "$setup_directory_file"
fi

# ---------------------------------------------------------------------------
# Xcode platform targets (build + optional test for iOS, watchOS, etc.)
# ---------------------------------------------------------------------------
if [[ -n "$xcode_targets_json" && "$xcode_targets_json" != "null" && "$xcode_targets_json" != '[]' ]]; then
  if [[ -n "$setup_command" ]]; then
    cd "$setup_directory"
  fi
  target_count=$(echo "$xcode_targets_json" | jq 'length')
  log "Running $target_count xcodebuild target(s)"

  # The target invocations pass -quiet, since a green run's full xcodebuild
  # output is thousands of lines. XCODE_DEBUG_OUTPUT drops it, because a failing
  # target is often impossible to diagnose from the summary alone.
  quiet_arg=("-quiet")
  if [[ "$xcode_debug_output" == "true" ]]; then
    quiet_arg=()
  fi

  for i in $(seq 0 $((target_count - 1))); do
    target=$(echo "$xcode_targets_json" | jq -c ".[$i]")
    platform=$(echo "$target" | jq -r '.platform')
    scheme=$(echo "$target" | jq -r '.scheme')
    build_dest=$(echo "$target" | jq -r '.build_destination // empty')
    test_dest=$(echo "$target" | jq -r '.test_destination // empty')
    # jq's `//` treats false as absent, so a target that asks for a test without a
    # build would be built anyway.
    do_build=$(echo "$target" | jq -r 'if .build == null then true else .build end')
    do_test=$(echo "$target" | jq -r '.test // false')

    # A target asking for work with no destination to do it on would otherwise be
    # skipped without a word and the job would pass. The generator always fills
    # both, so this is reachable only from a hand-written matrix.
    if [[ "$do_build" == "true" && -z "$build_dest" ]]; then
      log "ERROR: $platform target has build: true but no build_destination"
      exit 1
    fi
    if [[ "$do_test" == "true" && -z "$test_dest" ]]; then
      log "ERROR: $platform target has test: true but no test_destination"
      exit 1
    fi

    if [[ "$do_build" == "true" && -n "$build_dest" ]]; then
      # build-for-testing, not build, so the test code is type-checked on a platform
      # where the tests are not run. It succeeds on a package with no test targets.
      log "$platform build: xcodebuild -scheme $scheme -destination $build_dest build-for-testing"
      /usr/bin/xcodebuild ${quiet_arg[@]+"${quiet_arg[@]}"} -scheme "$scheme" -destination "$build_dest" build-for-testing
    fi

    if [[ "$do_test" == "true" && -n "$test_dest" ]]; then
      log "$platform test: xcodebuild -scheme $scheme -destination $test_dest test"
      /usr/bin/xcrun simctl shutdown all
      /usr/bin/xcodebuild ${quiet_arg[@]+"${quiet_arg[@]}"} -scheme "$scheme" -destination "$test_dest" test
    fi
  done
fi
