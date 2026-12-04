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
  /// The one toolchain published for FreeBSD.
  private static let toolchainURL =
    "https://download.swift.org/tmp-ci-nightly/development/freebsd-14_ci_latest.tar.gz"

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

    let supportedOSVersionPrefix = ["14", "15"]

    // Only the 14 toolchain is published. Later releases run it through the compat14x
    // package, so any release outside the known prefixes is untested and fails here.
    for osVersion in self.osVersions {
      let isSupported = supportedOSVersionPrefix.contains { prefix in
        osVersion == prefix || osVersion.hasPrefix("\(prefix).")
      }
      if !isSupported {
        fatal(
          "FreeBSD \(osVersion) is not supported; freebsd_os_versions supports releases \(supportedOSVersionPrefix.joined(separator: ", "))."
        )
      }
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
              swiftURL: FreeBSDJobs.toolchainURL,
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
