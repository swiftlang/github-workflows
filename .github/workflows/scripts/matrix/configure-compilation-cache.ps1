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
# Enables SwiftPM compilation caching for the package in the working directory,
# using the swift on PATH.
#
# Environment variables:
#   SWIFT_COMPILATION_CACHE_PATH       - Path to the compilation cache.
#   SWIFT_COMPILATION_CACHE_SIZE_LIMIT - Cache size limit.

$ErrorActionPreference = "Stop"

$cachePath = $env:SWIFT_COMPILATION_CACHE_PATH
$sizeLimit = $env:SWIFT_COMPILATION_CACHE_SIZE_LIMIT

if ([string]::IsNullOrEmpty($cachePath)) {
    Write-Host "** ERROR: SWIFT_COMPILATION_CACHE_PATH is not set"
    exit 1
}

$packageDirectory = (Get-Location).Path
while (-not (Test-Path -LiteralPath (Join-Path $packageDirectory "Package.swift") -PathType Leaf)) {
    $parent = Split-Path -Path $packageDirectory -Parent
    if ([string]::IsNullOrEmpty($parent) -or $parent -eq $packageDirectory) {
        Write-Host "::notice::Compilation caching was requested, but there is no Package.swift in $((Get-Location).Path) or an ancestor. Continuing with caching disabled."
        exit 0
    }
    $packageDirectory = $parent
}

$ErrorActionPreference = "Continue"
& swift package build-cache --help *> $null
$probeExitCode = $LASTEXITCODE
$ErrorActionPreference = "Stop"
if ($probeExitCode -ne 0) {
    Write-Host "::notice::Compilation caching was requested, but this toolchain's SwiftPM has no 'build-cache' command. Continuing with caching disabled."
    exit 0
}

New-Item -ItemType Directory -Force -Path $cachePath | Out-Null

$configureArguments = @("package", "build-cache", "configure", "--enable-caching", "--path", $cachePath)
if (-not [string]::IsNullOrEmpty($sizeLimit)) {
    $configureArguments += @("--size-limit", $sizeLimit)
}

Write-Host "** Enabling compilation caching at $cachePath"
& swift @configureArguments
if ($LASTEXITCODE -ne 0) {
    exit $LASTEXITCODE
}
& swift package build-cache get-configuration
exit $LASTEXITCODE
