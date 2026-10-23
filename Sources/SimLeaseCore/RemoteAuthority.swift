import Foundation

/// Fail-closed signal: the authority Mac couldn't be reached, so we refuse rather than
/// risk two Macs installing on one phone. `--force-local` is the escape hatch.
public struct AuthorityUnreachable: Error, CustomStringConvertible {
    public let host: String
    public let detail: String
    public var description: String {
        "simlease: can't reach the device-lease authority \(host) — \(detail)\n"
            + "         wait and retry, run the claim on \(host), or use --force-local to lease on this Mac alone"
    }
}

/// A non-busy error the authority reported (e.g. no device, already holds one).
public struct RemoteRefused: Error, CustomStringConvertible {
    public let detail: String
    public var description: String { detail }
}

/// The JSON a forwarded `claim --physical --json` returns: the lease on success, or an
/// `error`/`detail` pair. One shape so the client never parses human text.
public struct RemoteClaimResponse: Codable {
    public var udid: String? = nil
    public var device: String? = nil
    public var model: String? = nil
    public var reused: Bool? = nil
    public var reachable: Bool? = nil
    public var host: String? = nil
    public var error: String? = nil   // "busy" is retryable; anything else is fatal
    public var detail: String? = nil

    public init(udid: String? = nil, device: String? = nil, model: String? = nil,
                reused: Bool? = nil, reachable: Bool? = nil, host: String? = nil,
                error: String? = nil, detail: String? = nil) {
        self.udid = udid; self.device = device; self.model = model
        self.reused = reused; self.reachable = reachable; self.host = host
        self.error = error; self.detail = detail
    }
}

public struct RemoteReleaseResponse: Codable {
    public var released: Bool
    public var device: String? = nil
    public var label: String? = nil

    public init(released: Bool, device: String? = nil, label: String? = nil) {
        self.released = released; self.device = device; self.label = label
    }
}

public struct RemoteRenewResponse: Codable {
    public var renewed: Bool
    public var device: String? = nil
    public var expiresAt: Date? = nil

    public init(renewed: Bool, device: String? = nil, expiresAt: Date? = nil) {
        self.renewed = renewed; self.device = device; self.expiresAt = expiresAt
    }
}

public extension AllocatorError {
    /// Stable machine key for the forwarded-claim JSON; "busy" is the retryable one.
    var jsonKind: String {
        switch self {
        case .physicalDeviceBusy: return "busy"
        case .noPhysicalDevice: return "no_device"
        case .alreadyHoldsPhysicalDevice: return "already_holds"
        case .noDeviceAvailable: return "no_simulator"
        }
    }
}

/// Forwards physical-device operations to the authority Mac over ssh. The authority runs
/// its own simlease against its one registry and lock, so a single serialization point
/// arbitrates every Mac's installs. Only this thin client layer is new; the authority
/// side is the ordinary local code path.
public struct RemoteAuthority {
    let host: String            // ssh destination, e.g. "jayson-mini"
    let command: String         // how to invoke simlease there
    let me: String              // this Mac's host name, stamped as the lease owner
    let runner: ProcessRunner

    public init(config: Config, me: String, runner: ProcessRunner = ShellRunner()) {
        self.host = config.authorityHost ?? ""
        self.command = config.remoteCommand
        self.me = me
        self.runner = runner
    }

    /// Wraps a token so the authority's shell sees it verbatim — safe for spaces and the
    /// apostrophe in names like "Jayson's iPhone".
    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func ssh(_ remoteArgs: [String], stdin: Data? = nil) throws -> ProcessResult {
        let remote = ([command] + remoteArgs).map(RemoteAuthority.shellQuote).joined(separator: " ")
        // -T: no pty; a short connect timeout makes a sleeping authority fail fast, and
        // BatchMode keeps ssh from blocking on a password prompt.
        return try runner.run(["ssh", "-T", "-o", "ConnectTimeout=8", "-o", "BatchMode=yes", host, remote],
                              stdin: stdin)
    }

    /// Transport is OK only when the authority actually ran simlease and returned JSON on
    /// stdout. ssh's own failures (code 255, or no JSON) are treated as unreachable — the
    /// fail-closed case, since we never infer "probably free" from silence.
    private func decode<T: Decodable>(_ type: T.Type, _ result: ProcessResult) throws -> T {
        guard let data = result.stdout.data(using: .utf8),
              let value = try? JSONDecoder.iso8601.decode(type, from: data) else {
            let why = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AuthorityUnreachable(host: host, detail: why.isEmpty ? "ssh failed (exit \(result.status))" : why)
        }
        return value
    }

    /// Leases a device on the authority against the client's own reachable devices.
    /// Throws `AllocatorError.physicalDeviceBusy` (so the wait loop retries) on a busy
    /// device, `AuthorityUnreachable` when the authority can't be reached.
    public func claimDevice(_ request: DeviceClaimRequest, devices: [PhysicalDevice]) throws -> DeviceClaimResult {
        var args = ["claim", "--physical", "--json",
                    "--origin-host", me,
                    "--origin-workdir", request.workdir,
                    "--label", request.label,
                    "--agent", request.agent,
                    "--ttl", String(Int(request.ttl)),
                    "--devices-stdin"]
        if let device = request.device { args += ["--device", device] }
        let payload = try JSONEncoder().encode(devices)
        let response = try decode(RemoteClaimResponse.self, ssh(args, stdin: payload))
        if let error = response.error {
            if error == "busy" { throw AllocatorError.physicalDeviceBusy(response.detail ?? "device busy") }
            throw RemoteRefused(detail: response.detail ?? "simlease: \(error)")
        }
        guard let udid = response.udid else {
            throw RemoteRefused(detail: "simlease: malformed response from \(host)")
        }
        return DeviceClaimResult(udid: udid, name: response.device ?? "?", model: response.model ?? "?",
                                 reused: response.reused ?? false, reachable: response.reachable ?? false)
    }

    public func releaseDevice(workdir: String?, udid: String?, label: String?) throws -> RemoteReleaseResponse {
        var args = ["release", "--physical", "--json", "--origin-host", me]
        if let workdir { args += ["--origin-workdir", workdir] }
        if let udid { args += ["--udid", udid] }
        if let label { args += ["--label", label] }
        return try decode(RemoteReleaseResponse.self, ssh(args))
    }

    public func renewDevice(workdir: String, ttl: TimeInterval) throws -> RemoteRenewResponse {
        let args = ["renew", "--json", "--origin-host", me, "--origin-workdir", workdir,
                    "--ttl", String(Int(ttl))]
        return try decode(RemoteRenewResponse.self, ssh(args))
    }

    /// The authority's physical-device leases (keyed by hardware UDID), for `status`.
    public func deviceLeases() throws -> [String: Lease] {
        struct Partial: Decodable { var deviceLeases: [String: Lease]? }
        return try decode(Partial.self, ssh(["status", "--json", "--leased"])).deviceLeases ?? [:]
    }
}

extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
