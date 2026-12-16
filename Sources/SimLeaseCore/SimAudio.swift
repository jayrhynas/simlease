import Foundation

/// Routes a simulator's audio output. Simulator audio on the Mac's speakers pops and
/// crackles, so leased simulators are muted by default: their output goes to a silent
/// virtual device (BlackHole 2ch) unless the lease is marked audible.
///
/// The route is per simulator (Xcode 27's Device Hub "Sound Output"). It survives a
/// reboot and `simctl clone`, but erasing a simulator or creating one starts it on the
/// Mac's default output, and it can only be set while the simulator is booted.
public struct SimAudio {
    /// The output muted simulators are routed to.
    public static let defaultMuteOutput = "BlackHole2ch_UID"

    public enum Outcome: Equatable {
        /// Routed to the mute device.
        case muted
        /// Following the Mac's default output.
        case audible
        /// The mute device isn't installed on this Mac; the route was left alone.
        case muteDeviceMissing(String)
        case failed(String)
    }

    let runner: ProcessRunner

    public init(runner: ProcessRunner = ShellRunner()) {
        self.runner = runner
    }

    /// The device muted simulators go to: SIMLEASE_MUTE_OUTPUT when set (empty turns
    /// muting off), else BlackHole 2ch.
    public static func muteOutput(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let value = environment["SIMLEASE_MUTE_OUTPUT"] else { return defaultMuteOutput }
        return value.isEmpty ? nil : value
    }

    /// Host output devices the simulator can use, by UID, from `simctl io enumerate`.
    public func hostOutputs(_ udid: String) -> [String: String] {
        guard let result = try? runner.run(["xcrun", "simctl", "io", udid, "enumerate"]),
              result.status == 0 else { return [:] }
        return SimAudio.parseHostOutputs(result.stdout)
    }

    /// Parses the "Host Audio Devices:" block: `UID: Name (N In / M Out)`, keeping
    /// devices with at least one output channel.
    static func parseHostOutputs(_ text: String) -> [String: String] {
        var outputs: [String: String] = [:]
        var inBlock = false
        let pattern = try! NSRegularExpression(pattern: #"^\s+(\S+): (.*) \((\d+) In / (\d+) Out\)\s*$"#)
        for line in text.components(separatedBy: .newlines) {
            if line.trimmingCharacters(in: .whitespaces) == "Host Audio Devices:" { inBlock = true; continue }
            guard inBlock else { continue }
            let range = NSRange(line.startIndex..., in: line)
            guard let match = pattern.firstMatch(in: line, range: range) else { break }
            func group(_ index: Int) -> String { String(line[Range(match.range(at: index), in: line)!]) }
            if (Int(group(4)) ?? 0) > 0 { outputs[group(1)] = group(2) }
        }
        return outputs
    }

    /// Mutes or unmutes a booted simulator. Muting checks the mute device exists first:
    /// `devicectl` accepts an unknown UID without complaint and pins the simulator to
    /// the Mac's speakers instead.
    @discardableResult
    public func apply(_ udid: String, audible: Bool, muteOutput: String? = SimAudio.muteOutput()) -> Outcome {
        let target: String
        if audible {
            target = "systemDefault"
        } else {
            guard let muteOutput else { return .audible }
            guard hostOutputs(udid)[muteOutput] != nil else { return .muteDeviceMissing(muteOutput) }
            target = muteOutput
        }
        let result = try? runner.run(["xcrun", "devicectl", "device", "settings", "audio",
                                      "-d", udid, "--output-device", target, "-q"])
        guard let result, result.status == 0 else {
            let message = result?.stderr.trimmingCharacters(in: .whitespacesAndNewlines) ?? "devicectl didn't run"
            return .failed(message.isEmpty ? "devicectl exited \(result?.status ?? -1)" : message)
        }
        return audible ? .audible : .muted
    }

    /// The current output route as `simctl io enumerate` describes it, e.g.
    /// "Host Audio Device #BlackHole2ch_UID" or "Default Host Audio Device".
    public func currentRoute(_ udid: String) -> String? {
        guard let result = try? runner.run(["xcrun", "simctl", "io", udid, "enumerate"]),
              result.status == 0 else { return nil }
        for line in result.stdout.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Guest Audio Output -> ") {
                return String(trimmed.dropFirst("Guest Audio Output -> ".count))
            }
        }
        return nil
    }
}
