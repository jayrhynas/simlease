import Foundation

public struct ProcessResult {
    public let status: Int32
    public let stdout: String
    public let stderr: String

    public init(status: Int32, stdout: String, stderr: String) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
}

public protocol ProcessRunner {
    func run(_ arguments: [String]) throws -> ProcessResult
    /// Runs the command feeding `stdin` to it. A protocol requirement (not just an
    /// extension) so a call through `ProcessRunner` dispatches to ShellRunner's real
    /// implementation; the default lets existing runners and test fakes skip it.
    func run(_ arguments: [String], stdin: Data?) throws -> ProcessResult
}

public extension ProcessRunner {
    func run(_ arguments: [String], stdin: Data?) throws -> ProcessResult {
        try run(arguments)
    }
}

public struct ShellRunner: ProcessRunner {
    public init() {}

    public func run(_ arguments: [String]) throws -> ProcessResult {
        try run(arguments, stdin: nil)
    }

    /// Runs a command, optionally feeding `stdin` to it. Used to pipe the candidate
    /// device list to `ssh <authority> simlease …` without quoting it onto the command
    /// line. `stdin` is written and closed before stdout is drained, so keep it small
    /// (a device list is a few hundred bytes).
    public func run(_ arguments: [String], stdin: Data?) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let input = stdin.map { _ in Pipe() }
        if let input { process.standardInput = input }
        try process.run()
        if let input, let stdin {
            input.fileHandleForWriting.write(stdin)
            try? input.fileHandleForWriting.close()
        }
        let stdout = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        return ProcessResult(status: process.terminationStatus, stdout: stdout, stderr: stderr)
    }
}

public struct Device: Equatable {
    public let udid: String
    public let name: String
    public let state: String
    public let runtime: String
    public let isAvailable: Bool
    /// The simulator's device type identifier; nil when simctl doesn't report it.
    public let deviceTypeID: String?
}

public enum SimctlError: Error, CustomStringConvertible {
    case commandFailed(String, String)

    public var description: String {
        switch self {
        case .commandFailed(let command, let stderr):
            return "simctl \(command) failed: \(stderr)"
        }
    }
}

public struct Simctl {
    let runner: ProcessRunner

    public init(runner: ProcessRunner = ShellRunner()) {
        self.runner = runner
    }

    func listJSON(_ what: String, extra: [String] = []) throws -> [String: Any] {
        let result = try runner.run(["xcrun", "simctl", "list", "-j", what] + extra)
        let data = Data(result.stdout.utf8)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    public func devices(availableOnly: Bool) throws -> [Device] {
        let extra = availableOnly ? ["available"] : []
        let data = try listJSON("devices", extra: extra)["devices"] as? [String: [[String: Any]]] ?? [:]
        var result: [Device] = []
        for (runtime, list) in data {
            for entry in list {
                result.append(Device(
                    udid: entry["udid"] as? String ?? "",
                    name: entry["name"] as? String ?? "?",
                    state: entry["state"] as? String ?? "?",
                    runtime: runtime,
                    isAvailable: entry["isAvailable"] as? Bool ?? true,
                    deviceTypeID: entry["deviceTypeIdentifier"] as? String))
            }
        }
        return result.sorted { $0.udid < $1.udid }
    }

    public func create(name: String, deviceTypeID: String, runtimeID: String) throws -> String {
        let result = try runner.run(["xcrun", "simctl", "create", name, deviceTypeID, runtimeID])
        guard result.status == 0 else { throw SimctlError.commandFailed("create", result.stderr) }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func delete(_ udid: String) {
        _ = try? runner.run(["xcrun", "simctl", "delete", udid])
    }

    public func shutdown(_ udid: String) {
        _ = try? runner.run(["xcrun", "simctl", "shutdown", udid])
    }

    public func boot(_ udid: String) {
        _ = try? runner.run(["xcrun", "simctl", "boot", udid])
    }

    @discardableResult
    public func rename(_ udid: String, to name: String) -> Bool {
        guard let result = try? runner.run(["xcrun", "simctl", "rename", udid, name]) else { return false }
        if result.status != 0 {
            FileHandle.standardError.write(Data("simlease: rename of \(udid.prefix(8)) failed (non-fatal)\n".utf8))
        }
        return result.status == 0
    }

    public func deviceTypes() throws -> [(name: String, id: String)] {
        let list = try listJSON("devicetypes")["devicetypes"] as? [[String: Any]] ?? []
        return list.compactMap { deviceType in
            guard let name = deviceType["name"] as? String,
                  let id = deviceType["identifier"] as? String else { return nil }
            return (name, id)
        }
    }

    public func preferredDeviceType(from preferred: [String]) throws -> (name: String, id: String)? {
        let types = try deviceTypes()
        for name in preferred {
            if let match = types.first(where: { $0.name == name }) { return match }
        }
        return types.first { $0.name.contains("iPhone") }
    }

    /// The newest available iOS runtime that can run `deviceTypeID`.
    ///
    /// Some devices only run on a runtime of their own: the iPhone Duo needs
    /// `iOS-27-2-iPhone19-4`, whose `supportedDeviceTypes` lists only the Duo, while the
    /// generic `iOS-27-2` of the same version doesn't list it, so `simctl create` on the
    /// generic one fails with "Incompatible device". Among runtimes of the same version,
    /// prefers the one most of `inUse` (the runtimes existing simulators of this type run)
    /// names. A runtime that doesn't report `supportedDeviceTypes` is assumed to support
    /// every device type.
    public func runtime(for deviceTypeID: String, inUse: [String] = []) throws -> String? {
        let list = try listJSON("runtimes")["runtimes"] as? [[String: Any]] ?? []
        let uses = Dictionary(inUse.map { ($0, 1) }, uniquingKeysWith: +)
        let candidates: [(id: String, version: String)] = list.compactMap { runtime in
            guard runtime["isAvailable"] as? Bool ?? false,
                  (runtime["name"] as? String ?? "").hasPrefix("iOS"),
                  let id = runtime["identifier"] as? String else { return nil }
            if let supported = runtime["supportedDeviceTypes"] as? [[String: Any]],
               !supported.contains(where: { $0["identifier"] as? String == deviceTypeID }) {
                return nil
            }
            return (id, runtime["version"] as? String ?? "")
        }
        return candidates.sorted { left, right in
            let byVersion = left.version.compare(right.version, options: .numeric)
            if byVersion != .orderedSame { return byVersion == .orderedDescending }
            let leftUses = uses[left.id, default: 0], rightUses = uses[right.id, default: 0]
            if leftUses != rightUses { return leftUses > rightUses }
            return left.id < right.id
        }.first?.id
    }
}
