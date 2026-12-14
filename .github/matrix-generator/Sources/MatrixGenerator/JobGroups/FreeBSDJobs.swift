//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2026 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

import Foundation

/// The FreeBSD entries, which carry a virtual machine and a toolchain URL rather than a
/// `swift_build`.
struct FreeBSDJobs: JobGroup {
  /// The toolchain published for each supported FreeBSD major release.
  private static let toolchainURLs = [
    "14": "https://download.swift.org/tmp-ci-nightly/development/freebsd-14_ci_latest.tar.gz",
    "15": "https://download.swift.org/tmp-ci-nightly/development/freebsd-15_ci_latest.tar.gz",
  ]

  /// The major release of an OS version, e.g. "15" for "15.1".
  private static func majorVersion(of osVersion: String) -> String {
    String(osVersion.prefix { $0 != "." })
  }

  var settings: JobGroupSettings
  var setupCommand: String
  var osVersions: [String]
  var buildFlags: String
  var environmentVariables: String

  func validate(against minimum: MinimumVersion) {
    self.validateSettings(against: minimum)
    // One FreeBSD toolchain is published, so a version naming anything else would produce a
    // job labeled for a toolchain it does not install.
    for version in self.settings.versions where version != "nightly-main" {
      fatal("FreeBSD supports only the nightly-main Swift version, not '\(version)'.")
    }

    // Toolchains are named by major release, so an OS version without one would install a
    // toolchain built for a release the job is not labeled for.
    let supported = FreeBSDJobs.toolchainURLs.keys.sorted()
    for osVersion in self.osVersions
    where FreeBSDJobs.toolchainURLs[FreeBSDJobs.majorVersion(of: osVersion)] == nil {
      fatal(
        "FreeBSD \(osVersion) is not supported; freebsd_os_versions supports releases \(supported.joined(separator: ", "))."
      )
    }
  }

  var entries: [MatrixEntry] {
    self.osVersions.flatMap { osVersion in
      self.settings.commands.flatMap { variant in
        variant.versions(among: self.settings.versions).map { version in
          MatrixEntry(
            platform: .freeBSD,
            name: self.settings.name(
              "\(self.settings.namePrefix) \(version) - \(osVersion) - x86_64",
              for: variant
            ),
            runner: ["ubuntu-24.04"],
            freeBSDBuild: MatrixEntry.FreeBSDBuild(
              osVersion: osVersion,
              swiftVersion: version,
              swiftURL: FreeBSDJobs.toolchainURLs[FreeBSDJobs.majorVersion(of: osVersion)] ?? "",
              buildFlags: self.buildFlags,
              envVars: self.environmentVariables
            ),
            setupCommand: self.setupCommand,
            command: variant.command,
            commandArguments: [],
            env: .object([:])
          )
        }
      }
    }
  }
}
