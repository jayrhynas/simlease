import Foundation

public struct Lease: Codable, Equatable {
    public var label: String
    public var agent: String
    public var workdir: String
    public var originalName: String
    public var renamed: Bool
    public var created: Bool
    public var claimedAt: Date
    public var expiresAt: Date
    /// The Mac that owns this lease — where `workdir` lives and the build installs.
    /// Nil means the Mac holding this registry: every simulator lease, and device
    /// leases claimed before cross-machine coordination. A device leased through an
    /// authority on behalf of another Mac records that Mac's host name here, so the
    /// authority can tell a remote lease from one of its own (it must not reap a
    /// remote lease just because the workdir isn't on its own disk).
    public var host: String?
    /// True when this simulator's audio should play on the Mac (`claim --audible` or
    /// `simlease audio on`). Nil or false: its output is muted (see SimAudio).
    public var audible: Bool?

    public init(label: String, agent: String, workdir: String, originalName: String,
                renamed: Bool, created: Bool, claimedAt: Date, expiresAt: Date,
                host: String? = nil, audible: Bool? = nil) {
        self.label = label
        self.agent = agent
        self.workdir = workdir
        self.originalName = originalName
        self.renamed = renamed
        self.created = created
        self.claimedAt = claimedAt
        self.expiresAt = expiresAt
        self.host = host
        self.audible = audible
    }

    public var isAudible: Bool { audible ?? false }
}

public struct Registry: Codable, Equatable {
    public var schema: Int
    /// Simulator leases, keyed by simulator UDID.
    public var leases: [String: Lease]
    /// Physical device leases, keyed by hardware UDID.
    public var devices: [String: Lease]

    public static let empty = Registry(schema: 1, leases: [:], devices: [:])
    /// The newest schema this build reads.
    public static let currentSchema = 2

    public init(schema: Int, leases: [String: Lease], devices: [String: Lease] = [:]) {
        self.schema = schema
        self.leases = leases
        self.devices = devices
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decode(Int.self, forKey: .schema)
        leases = try container.decode([String: Lease].self, forKey: .leases)
        devices = try container.decodeIfPresent([String: Lease].self, forKey: .devices) ?? [:]
    }

    /// Schema 2 adds `devices`. Builds that only know schema 1 would treat a device
    /// lease as a vanished simulator, or drop the map on their next save, so the
    /// registry only claims schema 2 while it actually holds a device lease.
    var schemaForSaving: Int {
        devices.isEmpty ? 1 : 2
    }
}

public enum RegistryError: Error, CustomStringConvertible {
    case unsupportedSchema(Int)

    public var description: String {
        switch self {
        case .unsupportedSchema(let version):
            return "registry schema \(version) is newer than this simlease understands — upgrade simlease"
        }
    }
}

public enum RegistryStore {
    public static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func load(at url: URL) throws -> Registry {
        guard let data = try? Data(contentsOf: url) else { return .empty }
        do {
            let registry = try decoder.decode(Registry.self, from: data)
            guard registry.schema <= Registry.currentSchema else { throw RegistryError.unsupportedSchema(registry.schema) }
            return registry
        } catch let error as RegistryError {
            throw error
        } catch {
            try? FileManager.default.removeItem(atPath: url.path + ".corrupt")
            try? FileManager.default.moveItem(atPath: url.path, toPath: url.path + ".corrupt")
            FileHandle.standardError.write(Data("simlease: registry was corrupt, backed up to .corrupt\n".utf8))
            return .empty
        }
    }

    public static func save(_ registry: Registry, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var registry = registry
        registry.schema = registry.schemaForSaving
        let data = try encoder.encode(registry)
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".tmp")
        try data.write(to: tmp, options: .atomic)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }
}
