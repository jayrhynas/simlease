import Foundation

/// Cross-machine settings. A physical device is one piece of hardware that several
/// Macs can reach at once, so its leases can't live in each Mac's own registry —
/// they're arbitrated by one **authority** Mac that every other Mac defers to.
///
/// `authority_host` names that Mac (an ssh destination, e.g. "jayson-mini"). When it
/// is unset, or names this Mac, simlease behaves exactly as it always has: physical
/// leases are local. When it names another Mac, physical claims/releases are forwarded
/// there over ssh so a single registry and lock serialize every Mac's installs.
public struct Config: Equatable {
    public var authorityHost: String?
    /// How to invoke simlease on the authority (overridable if it isn't on PATH there).
    public var remoteCommand: String

    public init(authorityHost: String? = nil, remoteCommand: String = "simlease") {
        self.authorityHost = authorityHost
        self.remoteCommand = remoteCommand
    }

    /// The directory holding the registry and config, honoring SIMLEASE_HOME.
    public static func home() -> URL {
        ProcessInfo.processInfo.environment["SIMLEASE_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".simlease")
    }

    public static func path() -> URL {
        home().appendingPathComponent("config.json")
    }

    /// Loads `config.json`, then lets SIMLEASE_AUTHORITY override the authority host
    /// (handy for tests and one-off runs). A missing or unreadable file is just defaults.
    public static func load(at url: URL = Config.path()) -> Config {
        var config = Config()
        if let data = try? Data(contentsOf: url),
           let stored = try? decoder.decode(Stored.self, from: data) {
            config.authorityHost = stored.authorityHost
            config.remoteCommand = stored.remoteCommand ?? config.remoteCommand
        }
        let env = ProcessInfo.processInfo.environment
        if let authority = env["SIMLEASE_AUTHORITY"] {
            config.authorityHost = authority.isEmpty ? nil : authority
        }
        return config
    }

    public func save(to url: URL = Config.path()) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stored = Stored(authorityHost: authorityHost,
                            remoteCommand: remoteCommand == "simlease" ? nil : remoteCommand)
        try Self.encoder.encode(stored).write(to: url, options: .atomic)
    }

    /// This Mac's host name — what gets stamped on leases and compared against the
    /// authority. `scutil --get LocalHostName` matches the ssh/Tailscale short name
    /// (e.g. "jayson-mini"); SIMLEASE_LOCALHOST overrides it for tests.
    public static func localHost(runner: ProcessRunner = ShellRunner()) -> String {
        if let override = ProcessInfo.processInfo.environment["SIMLEASE_LOCALHOST"], !override.isEmpty {
            return override.lowercased()
        }
        if let result = try? runner.run(["scutil", "--get", "LocalHostName"]), result.status == 0 {
            let name = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name.lowercased() }
        }
        return (ProcessInfo.processInfo.hostName.components(separatedBy: ".").first ?? "localhost").lowercased()
    }

    /// True when physical leases are handled locally: no authority set, or it's this Mac.
    public func isAuthority(me: String) -> Bool {
        guard let authority = authorityHost, !authority.isEmpty else { return true }
        return authority.caseInsensitiveCompare(me) == .orderedSame
    }

    /// What `release` says when nothing matched. It names the Mac that looked (and the
    /// authority, when physical leases were checked there), since a shell that is
    /// quietly ssh'd into another Mac otherwise looks like a release that lost a lease.
    public func nothingToReleaseMessage(me: String, checkedAuthority: Bool) -> String {
        var message = "simlease: nothing to release on \(me)"
        if checkedAuthority, let authority = authorityHost, !authority.isEmpty, !isAuthority(me: me) {
            message += " (device leases checked on authority \(authority))"
        }
        return message
    }

    private struct Stored: Codable {
        var authorityHost: String?
        var remoteCommand: String?
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}
