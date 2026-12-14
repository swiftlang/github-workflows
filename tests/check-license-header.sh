#!/bin/bash
##===----------------------------------------------------------------------===##
##
## This source file is part of the Swift.org open source project
##
## Copyright (c) 2026 Apple Inc. and the Swift project authors
## Licensed under Apache License v2.0 with Runtime Library Exception
##
## See https://swift.org/LICENSE.txt for license information
##
##===----------------------------------------------------------------------===##

set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
tmpdir=$(mktemp -d)
trap 'rm -rf "${tmpdir}"' EXIT

mkdir -p "${tmpdir}/.github/workflows/scripts"
cp "${repo_root}/.github/workflows/scripts/check-license-header.sh" "${tmpdir}/.github/workflows/scripts/check-license-header.sh"

cd "${tmpdir}"
git init -q

cat > WithContributors.swift <<'EOF'
//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift Logging API open source project
//
// Copyright (c) 2025 Apple Inc. and the Swift Logging API project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift Logging API project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//
EOF

cat > WithoutContributors.swift <<'EOF'
//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift Logging API open source project
//
// Copyright (c) 2025 Apple Inc. and the Swift Logging API project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//
EOF

git add WithContributors.swift WithoutContributors.swift

PROJECT_NAME="Swift Logging API" .github/workflows/scripts/check-license-header.sh

failures=0

license_header='##===----------------------------------------------------------------------===##
##
## This source file is part of the Demo open source project
##
## Copyright (c) 2026 Apple Inc. and the Demo project authors
## Licensed under Apache License v2.0
##
## See LICENSE.txt for license information
## See CONTRIBUTORS.txt for the list of Demo project authors
##
## SPDX-License-Identifier: Apache-2.0
##
##===----------------------------------------------------------------------===##'

# Makes an empty repository with a copy of the script that isn't tracked, and prints its path.
make_case_repo() {
    local case_dir
    case_dir=$(mktemp -d "${tmpdir}/case.XXXXXX")
    mkdir -p "${case_dir}/.github/workflows/scripts"
    cp "${repo_root}/.github/workflows/scripts/check-license-header.sh" "${case_dir}/.github/workflows/scripts/"
    git -C "${case_dir}" init -q
    echo "${case_dir}"
}

# Runs the check in the repository given as the first argument and prints "pass", "fail" when
# it reports a missing license header, or "error" when it stops for any other reason.
run_check() {
    local output
    if output=$(cd "$1" && PROJECT_NAME="Demo" .github/workflows/scripts/check-license-header.sh 2>&1); then
        echo "pass"
    elif [[ "${output}" == *"Found missing license header"* ]]; then
        echo "fail"
    else
        echo "error"
    fi
}

# Runs the check in a repository that holds only the file named in the first argument,
# with the contents in the second.
check_file() {
    local name="$1" contents="$2" case_dir
    case_dir=$(make_case_repo)
    printf '%s\n' "${contents}" > "${case_dir}/${name}"
    git -C "${case_dir}" add "${name}"
    run_check "${case_dir}"
}

expect() {
    local description="$1" expected="$2" actual="$3"
    if [[ "${actual}" == "${expected}" ]]; then
        echo "PASS: ${description}"
    else
        echo "FAIL: ${description}"
        echo "  expected: ${expected}"
        echo "  actual:   ${actual}"
        failures=$((failures + 1))
    fi
}

for shebang in '#!/bin/bash' '#!/usr/bin/env bash' '#!/usr/local/bin/bash' '#!/bin/sh -x' '#!/opt/tools-2024/bin/bash'; do
    expect "a shell script with '${shebang}' passes" "pass" \
        "$(check_file script.sh "${shebang}"$'\n'"${license_header}"$'\n\necho hello')"
done

for shebang in '#!/usr/bin/env python3' '#!/usr/bin/python3'; do
    expect "a Python script with '${shebang}' passes" "pass" \
        "$(check_file script.py "${shebang}"$'\n'"${license_header}"$'\n\nprint("hello")')"
done

for shebang in '#!/usr/bin/env ruby' '#!/usr/bin/env ruby -w'; do
    expect "a Ruby script with '${shebang}' passes" "pass" \
        "$(check_file script.rb "${shebang}"$'\n'"${license_header}"$'\n\nputs "hello"')"
done

expect "a shebang followed by a header without the CONTRIBUTORS.txt line passes" "pass" \
    "$(check_file script.sh $'#!/usr/bin/env bash\n'"$(sed '/CONTRIBUTORS\.txt/d' <<<"${license_header}")"$'\n\necho hello')"

expect "a shebang with no license header after it fails" "fail" \
    "$(check_file script.sh $'#!/usr/bin/env bash\necho hello')"

expect "a shebang followed by another project's license header fails" "fail" \
    "$(check_file script.sh $'#!/usr/bin/env bash\n'"${license_header//Demo/Other}"$'\n\necho hello')"

expect "a shell script without a shebang still fails" "fail" \
    "$(check_file script.sh "${license_header}"$'\n\necho hello')"

expect "a first line that is not a shebang still fails" "fail" \
    "$(check_file script.sh $'# A comment\n'"${license_header}"$'\n\necho hello')"

# Runs the check in a repository with a licensed script and two unlicensed ones, one of them in a
# directory with a space in its name. The first argument, if given, is the .licenseignore.
check_licenseignore() {
    local case_dir
    case_dir=$(make_case_repo)
    mkdir -p "${case_dir}/sub dir"
    printf '#!/bin/bash\n%s\n' "${license_header}" > "${case_dir}/licensed.sh"
    printf 'echo unlicensed\n' > "${case_dir}/unlicensed.sh"
    printf 'echo unlicensed\n' > "${case_dir}/sub dir/unlicensed.sh"
    git -C "${case_dir}" add licensed.sh unlicensed.sh "sub dir/unlicensed.sh"
    if [[ $# -gt 0 ]]; then
        printf '%s' "$1" > "${case_dir}/.licenseignore"
        git -C "${case_dir}" add .licenseignore
    fi
    run_check "${case_dir}"
}

expect "unlicensed files fail without a .licenseignore" "fail" "$(check_licenseignore)"

expect "an empty .licenseignore excludes nothing" "fail" "$(check_licenseignore '')"

expect "a .licenseignore excludes the paths it lists" "pass" \
    "$(check_licenseignore $'unlicensed.sh\nsub dir/unlicensed.sh\n')"

expect "a .licenseignore without a final newline still excludes its last path" "pass" \
    "$(check_licenseignore $'unlicensed.sh\nsub dir/unlicensed.sh')"

expect "a .licenseignore that misses a path still fails" "fail" \
    "$(check_licenseignore $'unlicensed.sh\n')"

if [[ "${failures}" -ne 0 ]]; then
    echo "${failures} failure(s)"
    exit 1
fi
