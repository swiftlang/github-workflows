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

// Picks a simulator for an xcodebuild target whose test_destination is `auto`, and prints
// its destination (e.g. `id=1A2B3C4D-...`, or `id=1A2B3C4D-...,variant=xrsimulator` on
// visionOS). job-runner-macos.sh runs this as `xcrun swift pick-simulator.swift <platform>`.
//
// We can't hardcode a device name like `name=Apple Watch Ultra 3 (49mm)`, because each
// Xcode ships its own simulator device set, and a CI runner carries several Xcodes at once.
// Rarely is a single device name valid across all of them. A name alone also doesn't pin
// the OS version, so xcodebuild could pick a runtime that belongs to a different Xcode, and
// we don't want to test on a random OS version.
//
// So instead, we look up the simulator at run time, for the Xcode that DEVELOPER_DIR
// selects, for a given platform:
//
// 1. Read the build (e.g. 23C57) of that Xcode's simulator SDK.
// 2. Pick the installed runtime Xcode pairs with that build, the way Xcode does, from the
//    SDK-to-simulator mappings in its downloadable index. That is the runtime
//    `xcodebuild -downloadAllPlatforms` installs for the SDK, and it isn't always the one of
//    the SDK's own version: the index maps the iOS 26.2 SDK (23C57) to iOS 26.3.1 as well as
//    26.2, and Xcode takes the newer, so 26.3.1 is what a prepared runner has. xcodebuild
//    would run tests on other installed runtimes, too, but those don't belong to this Xcode.
//    `pairedRuntimeBuild` has the rules. Of several installed runtimes with that build, we
//    take the one supporting the most device types.
// 3. Pick the newest model among the available devices on that runtime, looking only at the
//    platform's own family (e.g. iPhone for iOS, Apple TV for tvOS), never at another kind
//    of device the runtime also supports. "Newest" means the device type that requires the
//    newest OS, and ties go to the first by name.
//
// The index is the local copy the runner was prepared with, which the DVTDownloadableIndex
// default in com.apple.dt.Xcode contains.
//
// This way, the same Xcode and simulators always give the same device, and a new Xcode
// automatically picks the newest device from its own set, without us having to update
// anything. Note that different Xcodes can pick different devices, and that's a feature
// here, not a bug.
//
// Arguments:
//   <platform>  'iOS', 'watchOS', 'tvOS', or 'visionOS'.
//
// Environment variables:
//   PICK_SIMULATOR_SDKS_FILE   - A file with `xcodebuild -showsdks -json` output, used
//                                instead of running it. Only used by the tests.
//   PICK_SIMULATOR_SIMCTL_FILE - A file with `xcrun simctl list --json` output, used
//                                instead of running it. Only used by the tests.
//   PICK_SIMULATOR_INDEX_FILE  - The downloadable index, as a path or a file:// URL, used
//                                instead of the one DVTDownloadableIndex names. Only used by
//                                the tests.

import Foundation

struct GenericError: Error, CustomStringConvertible {
  var description: String

  init(_ description: String) {
    self.description = description
  }
}

/// Logs to stderr, keeping stdout for the destination.
func log(_ message: String) {
  FileHandle.standardError.write(Data("** \(message)\n".utf8))
}

// MARK: - Platforms

/// What xcodebuild and CoreSimulator each call a platform, and the device family tested on
/// it, which is what a device type reports as its productFamily. A device of any other
/// family is never picked, even when it is the only one.
struct Platform {
  let name: String
  /// The simulator SDK built against for testing.
  let sdk: String
  /// The device SDK beside it, whose canonical name (e.g. iphoneos26.2) the index files the
  /// simulator SDK's mappings under.
  let deviceSDK: String
  let runtimePlatform: String
  let family: String

  var destinationVariant: String? = nil
  static let all = [
    Platform(
      name: "iOS",
      sdk: "iphonesimulator",
      deviceSDK: "iphoneos",
      runtimePlatform: "iOS",
      family: "iPhone"
    ),
    Platform(
      name: "watchOS",
      sdk: "watchsimulator",
      deviceSDK: "watchos",
      runtimePlatform: "watchOS",
      family: "Apple Watch"
    ),
    Platform(
      name: "tvOS",
      sdk: "appletvsimulator",
      deviceSDK: "appletvos",
      runtimePlatform: "tvOS",
      family: "Apple TV"
    ),
    Platform(
      name: "visionOS",
      sdk: "xrsimulator",
      deviceSDK: "xros",
      runtimePlatform: "xrOS",
      family: "Apple Vision",
      destinationVariant: "xrsimulator"
    ),
  ]
}

// MARK: - Inputs

/// One SDK in `xcodebuild -showsdks -json`.
struct SDK: Decodable {
  let canonicalName: String
  let platform: String
  let productBuildVersion: String?
}

/// `xcrun simctl list --json`.
struct SimctlList: Decodable {
  struct DeviceType: Decodable {
    let identifier: String
    let productFamily: String?
    /// The oldest OS the device type runs on, 27.0.0 being 0x1B0000, so it sorts as written.
    let minRuntimeVersion: Int?
  }

  struct Runtime: Decodable {
    struct SupportedDeviceType: Decodable {
      let name: String?
    }

    let identifier: String
    let name: String?
    let platform: String?
    let version: String?
    let buildversion: String?
    let isAvailable: Bool?
    let supportedDeviceTypes: [SupportedDeviceType]?
  }

  struct Device: Decodable {
    let name: String
    let udid: String
    let deviceTypeIdentifier: String?
    let isAvailable: Bool?
  }

  let devicetypes: [DeviceType]?
  let runtimes: [Runtime]
  let devices: [String: [Device]]
}

/// Runs the command and returns its standard output. Its standard error is passed through,
/// unless it is quiet.
func output(of command: [String], quiet: Bool = false) throws -> Data {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: command[0])
  process.arguments = Array(command.dropFirst())
  let pipe = Pipe()
  process.standardOutput = pipe
  if quiet {
    process.standardError = FileHandle.nullDevice
  }
  try process.run()
  let data = pipe.fileHandleForReading.readDataToEndOfFile()
  process.waitUntilExit()
  guard process.terminationStatus == 0 else {
    throw GenericError("`\(command.joined(separator: " "))` failed with exit code \(process.terminationStatus).")
  }
  return data
}

/// Decodes the output of the command, or the file the environment variable names instead.
func decodeOutput<T: Decodable>(_ type: T.Type, of command: [String], orFileIn variable: String) throws -> T {
  let data: Data
  if let path = ProcessInfo.processInfo.environment[variable], !path.isEmpty {
    data = try Data(contentsOf: URL(fileURLWithPath: path))
  } else {
    data = try output(of: command)
  }
  do {
    return try JSONDecoder().decode(type, from: data)
  } catch {
    throw GenericError("could not read the output of `\(command.joined(separator: " "))`: \(error)")
  }
}

/// The index the runner was prepared with, as a path or a file:// URL: the one in
/// PICK_SIMULATOR_INDEX_FILE, or else the one the DVTDownloadableIndex default names.
func indexLocation(sdkName: String) throws -> String {
  if let location = ProcessInfo.processInfo.environment["PICK_SIMULATOR_INDEX_FILE"], !location.isEmpty {
    return location
  }
  let defaults = ["/usr/bin/defaults", "read", "com.apple.dt.Xcode", "DVTDownloadableIndex"]
  if let data = try? output(of: defaults, quiet: true) {
    let location = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    if !location.isEmpty {
      return location
    }
  }
  throw GenericError(
    "no simulator index to pick a runtime for the \(sdkName) SDK with: DVTDownloadableIndex is not set in "
      + "com.apple.dt.Xcode. Point it at a local copy of the index, for example with "
      + "`defaults write com.apple.dt.Xcode DVTDownloadableIndex file:///path/to/index2.dvtdownloadableindex`, "
      + "or set test_destination."
  )
}

/// The path of the index, given as a path or a file:// URL. Only a local index is read.
func indexPath(_ location: String) throws -> String {
  if location.hasPrefix("/") {
    return location
  }
  if let url = URL(string: location), url.isFileURL {
    return url.path
  }
  throw GenericError(
    "the simulator index is \(location), which is not a local file. Only a local index is read, so that a change "
      + "on the server can't change the pick on a runner that was prepared before it."
  )
}

// MARK: - Matching runtimes to SDKs

/// A build version like 23C57 or 24B91016s, ordered as Xcode orders build versions: by major
/// number, major letter, minor number, and then minor letter, where a build with a minor
/// letter is newer than the same build without one.
struct BuildVersion: Hashable, Comparable, CustomStringConvertible {
  let description: String
  let majorNumber: Int
  let majorLetter: Character
  let minorNumber: Int
  let minorLetter: Character?

  /// Parses `^(\d+)([A-Z])(\d+)([a-z]?)$`, the form of a build version.
  init?(_ string: String) {
    func isDigit(_ character: Character) -> Bool { character >= "0" && character <= "9" }

    var rest = Substring(string)
    let majorDigits = rest.prefix(while: isDigit)
    rest = rest.dropFirst(majorDigits.count)
    guard let majorNumber = Int(majorDigits), let majorLetter = rest.first, majorLetter >= "A", majorLetter <= "Z"
    else { return nil }
    rest = rest.dropFirst()
    let minorDigits = rest.prefix(while: isDigit)
    rest = rest.dropFirst(minorDigits.count)
    guard let minorNumber = Int(minorDigits), rest.count <= 1 else { return nil }
    if let minorLetter = rest.first, minorLetter < "a" || minorLetter > "z" { return nil }

    self.description = string
    self.majorNumber = majorNumber
    self.majorLetter = majorLetter
    self.minorNumber = minorNumber
    self.minorLetter = rest.first
  }

  static func < (lhs: BuildVersion, rhs: BuildVersion) -> Bool {
    if lhs.majorNumber != rhs.majorNumber { return lhs.majorNumber < rhs.majorNumber }
    if lhs.majorLetter != rhs.majorLetter { return lhs.majorLetter < rhs.majorLetter }
    if lhs.minorNumber != rhs.minorNumber { return lhs.minorNumber < rhs.minorNumber }
    switch (lhs.minorLetter, rhs.minorLetter) {
    case (nil, .some): return true
    case (let lhsLetter?, let rhsLetter?): return lhsLetter < rhsLetter
    default: return false
    }
  }

  /// 1A10 is 0, 1A10a is 1, 1A10b is 2, and so on.
  var minorLetterNumber: Int {
    guard let minorLetter, let value = minorLetter.asciiValue, let a = Character("a").asciiValue else { return 0 }
    return Int(value - a) + 1
  }
}

/// How well a runtime build matches an SDK build: one of the affinities the index marks a
/// mapping with, or `unspecified` for a runtime the index doesn't name.
enum Affinity: String {
  case preferred
  case available
  case deprecated
  case unavailable
  /// Not in the index; for a runtime of the same or a nearby build when the index has no
  /// usable mapping for the SDK build.
  case unspecified

  var isUsable: Bool { self != .unavailable }
}

/// The affinity the index gives each runtime build for the SDK build, in the mappings filed
/// under the SDK identifier, the device SDK's canonical name (e.g. iphoneos26.2).
func indexAffinities(
  indexPath: String,
  sdkIdentifier: String,
  sdkBuild: BuildVersion
) throws -> [BuildVersion: Affinity] {
  let data: Data
  do {
    data = try Data(contentsOf: URL(fileURLWithPath: indexPath))
  } catch {
    throw GenericError("could not read the simulator index at \(indexPath): \(error.localizedDescription)")
  }
  guard let index = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
    throw GenericError("the simulator index at \(indexPath) is not a property list dictionary.")
  }
  let mappings = index["sdkToSimulatorMappings"] as? [[String: Any]] ?? []

  var affinities: [BuildVersion: Affinity] = [:]
  for mapping in mappings {
    guard mapping["sdkIdentifier"] as? String == sdkIdentifier,
      let sdkBuildString = mapping["sdkBuildUpdate"] as? String, BuildVersion(sdkBuildString) == sdkBuild
    else { continue }
    // A mapping that can't be read is skipped.
    guard let runtimeBuildString = mapping["simulatorBuildUpdate"] as? String,
      let runtimeBuild = BuildVersion(runtimeBuildString),
      let affinity = Affinity(rawValue: mapping["affinity"] as? String ?? Affinity.available.rawValue),
      affinity != .unspecified
    else {
      log("Skipping a simulator index mapping Xcode can't read: \(mapping)")
      continue
    }
    affinities[runtimeBuild] = affinity
  }
  return affinities
}

/// The installed runtime build Xcode pairs with the SDK build, and its affinity. Xcode takes,
/// in order:
///
/// 1. The newest runtime the index marks preferred for the SDK build,
/// 2. then the newest marked available (a mapping without an affinity is available),
/// 3. then the newest marked deprecated. A runtime marked unavailable is never used.
/// 4. When the index has no usable mapping for the SDK build, the runtime of the same build,
/// 5. or else the one closest to it, with the same major number and letter, and a minor
///    number at most 20 away.
///
/// The index maps an SDK build to runtime builds that can be of another version: the iOS
/// 26.2 SDK (23C57) maps to both iOS 26.2 (23C54) and iOS 26.3.1 (23D8133), and an iOS 27.1
/// SDK to iOS 27.0. Xcode ranks a runtime bundled in Xcode, and one set with
/// `simctl runtime match set`, above all of these. Neither is used on the runners, so neither
/// is handled here.
func pairedRuntimeBuild(
  installed: Set<BuildVersion>,
  sdkBuild: BuildVersion,
  indexAffinities: [BuildVersion: Affinity]
) -> (BuildVersion, Affinity)? {
  let hasUsableMapping = indexAffinities.values.contains(where: \.isUsable)
  func affinity(_ runtimeBuild: BuildVersion) -> Affinity {
    if let affinity = indexAffinities[runtimeBuild] {
      return affinity
    }
    // Without a usable mapping, Xcode allows the same build, or a nearby one. With one, it
    // allows only what the index names, so an SDK doesn't take the runtime of another beta.
    guard !hasUsableMapping else { return .unavailable }
    if runtimeBuild == sdkBuild {
      return .unspecified
    }
    if runtimeBuild.majorNumber == sdkBuild.majorNumber, runtimeBuild.majorLetter == sdkBuild.majorLetter,
      abs(runtimeBuild.minorNumber - sdkBuild.minorNumber) <= 20
    {
      return .unspecified
    }
    return .unavailable
  }

  for ranked in [Affinity.preferred, .available, .deprecated] {
    if let newest = installed.filter({ affinity($0) == ranked }).max() {
      return (newest, ranked)
    }
  }
  if installed.contains(sdkBuild), affinity(sdkBuild) == .unspecified {
    return (sdkBuild, .unspecified)
  }
  if let closest = closestBuild(installed.filter { affinity($0) == .unspecified }, to: sdkBuild) {
    return (closest, .unspecified)
  }
  return nil
}

/// The build closest to the SDK build: the nearest minor number, preferring newer on a tie,
/// and then the nearest minor letter when the minor number is the same, the lowest when it is
/// newer, and the highest when it is older.
func closestBuild(_ builds: Set<BuildVersion>, to sdkBuild: BuildVersion) -> BuildVersion? {
  func minorDifference(_ build: BuildVersion) -> Int { build.minorNumber - sdkBuild.minorNumber }
  func letterDifference(_ build: BuildVersion) -> Int { build.minorLetterNumber - sdkBuild.minorLetterNumber }

  /// The builds nearest by the difference, the newer ones when as many are older.
  func nearest(_ builds: [BuildVersion], by difference: (BuildVersion) -> Int) -> (Int, [BuildVersion])? {
    guard let best = builds.map({ abs(difference($0)) }).min() else { return nil }
    let nearest = builds.filter { abs(difference($0)) == best }
    let hasNewer = nearest.contains { difference($0) == best }
    let hasOlder = nearest.contains { difference($0) == -best }
    if best > 0, hasNewer, hasOlder {
      return (best, nearest.filter { difference($0) == best })
    }
    return (best, nearest)
  }

  guard let (minorDistance, nearestMinor) = nearest(Array(builds), by: minorDifference) else { return nil }
  let nearestLetter: [BuildVersion]
  if minorDistance == 0 {
    nearestLetter = nearest(nearestMinor, by: letterDifference)?.1 ?? []
  } else if let some = nearestMinor.first, some.minorNumber > sdkBuild.minorNumber {
    let lowest = nearestMinor.map(\.minorLetterNumber).min()
    nearestLetter = nearestMinor.filter { $0.minorLetterNumber == lowest }
  } else {
    let highest = nearestMinor.map(\.minorLetterNumber).max()
    nearestLetter = nearestMinor.filter { $0.minorLetterNumber == highest }
  }
  // Of builds as close as each other, the newest is taken, so the same runner always gives
  // the same pick.
  return nearestLetter.max()
}

// MARK: - Picking

/// The destination of the simulator to test the platform on, for the selected Xcode.
func pickSimulator(platformName: String) throws -> String {
  guard let platform = Platform.all.first(where: { $0.name == platformName }) else {
    throw GenericError(
      "no simulator to pick for platform '\(platformName)'; the platforms are iOS, watchOS, tvOS and visionOS."
    )
  }
  let sdks = try decodeOutput(
    [SDK].self,
    of: ["/usr/bin/xcodebuild", "-showsdks", "-json"],
    orFileIn: "PICK_SIMULATOR_SDKS_FILE"
  )
  let simctl = try decodeOutput(
    SimctlList.self,
    of: ["/usr/bin/xcrun", "simctl", "list", "--json"],
    orFileIn: "PICK_SIMULATOR_SIMCTL_FILE"
  )

  // 1. The SDK's build.
  guard let sdk = sdks.first(where: { $0.platform == platform.sdk }) else {
    let names = Set(sdks.map(\.canonicalName)).sorted().joined(separator: ", ")
    throw GenericError(
      "the selected Xcode has no \(platform.sdk) SDK to test \(platform.name) on. Its SDKs: \(names.isEmpty ? "none" : names)."
    )
  }
  guard let sdkBuildString = sdk.productBuildVersion, !sdkBuildString.isEmpty else {
    throw GenericError(
      "the selected Xcode's \(sdk.canonicalName) SDK has no productBuildVersion to find a simulator runtime by."
    )
  }
  guard let sdkBuild = BuildVersion(sdkBuildString) else {
    throw GenericError("the selected Xcode's \(sdk.canonicalName) SDK has a build Xcode can't read: \(sdkBuildString).")
  }
  // The index files a simulator SDK's mappings under the canonical name of the device SDK
  // that ships beside it, e.g. iphoneos26.2 for iphonesimulator26.2.
  guard let deviceSDK = sdks.first(where: { $0.platform == platform.deviceSDK }) else {
    throw GenericError(
      "the selected Xcode has no \(platform.deviceSDK) SDK beside its \(sdk.canonicalName) SDK, whose canonical "
        + "name the simulator index files the mappings for \(platform.name) under."
    )
  }

  // 2. The runtime Xcode pairs with it.
  let affinities = try indexAffinities(
    indexPath: try indexPath(try indexLocation(sdkName: sdk.canonicalName)),
    sdkIdentifier: deviceSDK.canonicalName,
    sdkBuild: sdkBuild
  )
  let runtimes = simctl.runtimes.filter { $0.platform == platform.runtimePlatform && $0.isAvailable == true }
  var installed: Set<BuildVersion> = []
  for runtime in runtimes {
    guard let buildString = runtime.buildversion else { continue }
    if let build = BuildVersion(buildString) {
      installed.insert(build)
    } else {
      log("Skipping the \(runtime.identifier) runtime, with a build Xcode can't read: \(buildString)")
    }
  }
  let paired = pairedRuntimeBuild(installed: installed, sdkBuild: sdkBuild, indexAffinities: affinities)
  guard let (runtimeBuild, affinity) = paired else {
    let mapped = affinities.sorted { $0.key < $1.key }.map { "\($0.key) (\($0.value.rawValue))" }
    let mappedSentence =
      mapped.isEmpty
      ? "The simulator index has no mappings for that build, so Xcode uses only a runtime of the same or a nearby build."
      : "The simulator index maps that build to \(mapped.joined(separator: ", "))."
    let installedList = runtimes.map { "\($0.version ?? $0.identifier) (\($0.buildversion ?? "no build"))" }
    throw GenericError(
      "none of the installed \(platform.name) simulator runtimes is one Xcode pairs with the \(sdk.canonicalName) SDK "
        + "(build \(sdkBuild)). \(mappedSentence) The installed \(platform.name) runtimes are: "
        + "\(installedList.isEmpty ? "none" : installedList.joined(separator: ", ")). Install one, for example with "
        + "`xcodebuild -downloadPlatform \(platform.name)`, or set test_destination."
    )
  }
  // Several runtimes can share a build. The one supporting the most device types is used,
  // and the identifier decides the rest, so the pick never depends on the order simctl lists
  // runtimes in. The paired build is one of theirs, so there is always one.
  guard
    let runtime = runtimes.filter({ $0.buildversion == runtimeBuild.description }).min(by: { lhs, rhs in
      let lhsTypes = lhs.supportedDeviceTypes?.count ?? 0
      let rhsTypes = rhs.supportedDeviceTypes?.count ?? 0
      return lhsTypes != rhsTypes ? lhsTypes > rhsTypes : lhs.identifier < rhs.identifier
    })
  else {
    throw GenericError("no installed \(platform.name) runtime has the paired build \(runtimeBuild).")
  }
  let runtimeName = runtime.name ?? runtime.identifier

  // 3. The newest device of the platform's family on that runtime. A device type without a
  // minRuntimeVersion sorts as the oldest, leaving those to the name.
  let deviceTypes = Dictionary(
    (simctl.devicetypes ?? []).map { ($0.identifier, $0) },
    uniquingKeysWith: { _, last in last }
  )
  func deviceType(_ device: SimctlList.Device) -> SimctlList.DeviceType? {
    device.deviceTypeIdentifier.flatMap { deviceTypes[$0] }
  }
  let device = (simctl.devices[runtime.identifier] ?? [])
    .filter { $0.isAvailable == true && deviceType($0)?.productFamily == platform.family }
    .min { lhs, rhs in
      let lhsMinimum = deviceType(lhs)?.minRuntimeVersion ?? 0
      let rhsMinimum = deviceType(rhs)?.minRuntimeVersion ?? 0
      return lhsMinimum != rhsMinimum ? lhsMinimum > rhsMinimum : lhs.name < rhs.name
    }
  guard let device else {
    throw GenericError(
      "the \(runtimeName) simulator runtime has no available \(platform.family) devices to test \(platform.name) on. "
        + "Create one with `xcrun simctl create`, or set test_destination."
    )
  }

  let how =
    affinity == .unspecified
    ? "not in the simulator index, so the same or a nearby build" : "\(affinity.rawValue) in the simulator index"
  log(
    "\(platform.name) test: picked \(device.name) (\(device.udid)) on \(runtimeName) (\(runtime.identifier), build "
      + "\(runtimeBuild)) for the \(sdk.canonicalName) SDK (build \(sdkBuild); \(how))"
  )
  return "id=\(device.udid)" + (platform.destinationVariant.map { ",variant=\($0)" } ?? "")
}

do {
  print(try pickSimulator(platformName: CommandLine.arguments.dropFirst().first ?? ""))
} catch {
  log("ERROR: \(error)")
  exit(1)
}
