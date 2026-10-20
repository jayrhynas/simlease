import Foundation

public struct SimLeasePaths {
    public let registry: URL
    public let lock: URL

    public init(registry: URL, lock: URL) {
        self.registry = registry
        self.lock = lock
    }

    public static func `default`() -> SimLeasePaths {
        // SIMLEASE_HOME points the CLI at a scratch registry (for trying things out).
        let base = ProcessInfo.processInfo.environment["SIMLEASE_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".simlease")
        return SimLeasePaths(registry: base.appendingPathComponent("registry.json"),
                             lock: base.appendingPathComponent("lock"))
    }
}

public struct ClaimRequest {
    public var label: String
    public var agent: String
    public var workdir: String
    public var deviceName: String?
    public var ttl: TimeInterval
    public var rename: Bool

    public init(label: String, agent: String, workdir: String,
                deviceName: String? = nil, ttl: TimeInterval = 7200, rename: Bool = true) {
        self.label = label
        self.agent = agent
        self.workdir = workdir
        self.deviceName = deviceName
        self.ttl = ttl
        self.rename = rename
    }
}

/// A request for a physical iPhone or iPad. Devices can't be created or renamed,
/// so the lease is purely a lock: one directory installs on the device at a time.
public struct DeviceClaimRequest {
    public var label: String
    public var agent: String
    public var workdir: String
    /// Device name ("Jayson's iPhone") or hardware UDID; nil takes any reachable free device.
    public var device: String?
    public var ttl: TimeInterval

    public init(label: String, agent: String, workdir: String,
                device: String? = nil, ttl: TimeInterval = 7200) {
        self.label = label
        self.agent = agent
        self.workdir = workdir
        self.device = device
        self.ttl = ttl
    }
}

public struct DeviceClaimResult {
    public let udid: String
    public let name: String
    public let model: String
    public let reused: Bool
    /// False when the device was claimed by name while it is unplugged or off the network.
    public let reachable: Bool
}

public struct ClaimResult {
    public let udid: String
    public let deviceName: String
    public let reused: Bool
    public let created: Bool
}

public enum AllocatorError: Error, CustomStringConvertible {
    case noDeviceAvailable(String)
    /// Every matching physical device is leased by another directory.
    case physicalDeviceBusy(String)
    case noPhysicalDevice(String)
    case alreadyHoldsPhysicalDevice(String)

    public var description: String {
        switch self {
        case .noDeviceAvailable(let detail):
            return "simlease: no simulator available — \(detail)"
        case .physicalDeviceBusy(let detail):
            return "simlease: device busy — \(detail)"
        case .noPhysicalDevice(let detail):
            return "simlease: no physical device available — \(detail)"
        case .alreadyHoldsPhysicalDevice(let detail):
            return "simlease: \(detail)"
        }
    }
}

public struct LeasedDevice {
    public let udid: String
    public let lease: Lease
    /// simctl state ("Booted", "Shutdown"), or nil when the device is gone.
    public let state: String?
}

public struct LeasedPhysicalDevice {
    public let udid: String
    public let lease: Lease
    /// Nil when the device is no longer paired with this Mac.
    public let device: PhysicalDevice?
}

/// Everything simlease knows about: the leased devices and the free ones
/// a `claim` could take right now, in the order it would take them.
public struct Inventory {
    public let schema: Int
    public let leased: [LeasedDevice]
    public let free: [Device]
    public let leasedPhysical: [LeasedPhysicalDevice]
    /// Unleased paired devices, reachable ones first in the order `claim --physical` takes them.
    public let freePhysical: [PhysicalDevice]
}

public struct Allocator {
    public static let defaultPreferred = ["iPhone 18 Pro", "iPhone 17 Pro", "iPhone 16 Pro", "iPhone 15 Pro"]
    static let gcGrace: TimeInterval = 60

    let simctl: Simctl
    let devicectl: Devicectl
    let paths: SimLeasePaths
    let preferred: [String]
    let now: () -> Date

    public init(simctl: Simctl = Simctl(), devicectl: Devicectl = Devicectl(),
                paths: SimLeasePaths = .default(),
                preferred: [String] = Allocator.defaultPreferred,
                now: @escaping () -> Date = { Date() }) {
        self.simctl = simctl
        self.devicectl = devicectl
        self.paths = paths
        self.preferred = preferred
        self.now = now
    }

    public static func lockedName(label: String, original: String) -> String {
        "🔒 \(label) · \(original)"
    }

    /// Lower is claimed first: named preferences, then any iPhone, then the rest.
    static func rank(_ name: String, in preferred: [String]) -> Int {
        if let index = preferred.firstIndex(of: name) { return index }
        return name.contains("iPhone") ? preferred.count : preferred.count + 1
    }

    /// Reachable before unreachable, iPhones before iPads, then by name.
    static func physicalClaimOrder(_ devices: [PhysicalDevice]) -> [PhysicalDevice] {
        devices.sorted {
            if $0.reachable != $1.reachable { return $0.reachable }
            let leftPhone = $0.family == "iPhone", rightPhone = $1.family == "iPhone"
            if leftPhone != rightPhone { return leftPhone }
            return $0.name == $1.name ? $0.udid < $1.udid : $0.name < $1.name
        }
    }

    func claimOrder(_ devices: [Device]) -> [Device] {
        devices.sorted {
            let left = Allocator.rank($0.name, in: preferred)
            let right = Allocator.rank($1.name, in: preferred)
            if left != right { return left < right }
            return $0.name == $1.name ? $0.udid < $1.udid : $0.name < $1.name
        }
    }

    func withLock<T>(_ body: () throws -> T) throws -> T {
        let lock = FileLock(path: paths.lock)
        try lock.acquire()
        defer { lock.release() }
        return try body()
    }

    func freeLease(_ udid: String, _ lease: Lease, presentUDIDs: Set<String>) {
        guard presentUDIDs.contains(udid) else { return }
        if lease.created {
            simctl.shutdown(udid)
            simctl.delete(udid)
        } else if lease.renamed {
            simctl.rename(udid, to: lease.originalName)
        }
    }

    func reap(_ registry: inout Registry, present: [Device]) -> [String] {
        let presentUDIDs = Set(present.map(\.udid))
        var freed: [String] = []
        for (udid, lease) in registry.leases {
            let expired = lease.expiresAt < now()
            let pastGrace = now().timeIntervalSince(lease.claimedAt) > Allocator.gcGrace
            let workdirGone = pastGrace && !FileManager.default.fileExists(atPath: lease.workdir)
            let vanished = !presentUDIDs.contains(udid)
            guard expired || workdirGone || vanished else { continue }
            freeLease(udid, lease, presentUDIDs: presentUDIDs)
            registry.leases.removeValue(forKey: udid)
            freed.append(udid)
        }
        // A phone that's unplugged or off the network is still the same phone, so
        // physical leases end only by TTL or a deleted worktree, never by absence.
        for (udid, lease) in registry.devices where isDead(lease) {
            registry.devices.removeValue(forKey: udid)
            freed.append(udid)
        }
        return freed.sorted()
    }

    func isDead(_ lease: Lease) -> Bool {
        let pastGrace = now().timeIntervalSince(lease.claimedAt) > Allocator.gcGrace
        return lease.expiresAt < now()
            || (pastGrace && !FileManager.default.fileExists(atPath: lease.workdir))
    }

    static func holder(_ lease: Lease, name: String, now: Date) -> String {
        let minutes = max(0, Int(lease.expiresAt.timeIntervalSince(now)) / 60)
        return "\(name) is leased to \"\(lease.label)\" (\(lease.agent), \(lease.workdir), \(minutes)m left)"
    }

    public func claim(_ request: ClaimRequest) throws -> ClaimResult {
        try withLock {
            var registry = try RegistryStore.load(at: paths.registry)
            let present = try simctl.devices(availableOnly: false)
            _ = reap(&registry, present: present)

            if let (udid, lease) = registry.leases.first(where: { $0.value.workdir == request.workdir }) {
                var renewed = lease
                renewed.label = request.label
                renewed.agent = request.agent
                renewed.expiresAt = now().addingTimeInterval(request.ttl)
                registry.leases[udid] = renewed
                try RegistryStore.save(registry, to: paths.registry)
                if renewed.renamed {
                    simctl.rename(udid, to: Allocator.lockedName(label: request.label,
                                                                 original: renewed.originalName))
                }
                return ClaimResult(udid: udid, deviceName: renewed.originalName,
                                   reused: true, created: false)
            }

            let free = claimOrder(try simctl.devices(availableOnly: true)
                .filter { $0.isAvailable && registry.leases[$0.udid] == nil })
            let order = request.deviceName.map { [$0] } ?? preferred
            let chosen: Device? = if let name = request.deviceName {
                free.first { $0.name == name }
            } else {
                free.first
            }

            if let device = chosen {
                let lease = Lease(label: request.label, agent: request.agent,
                                  workdir: request.workdir, originalName: device.name,
                                  renamed: request.rename, created: false,
                                  claimedAt: now(), expiresAt: now().addingTimeInterval(request.ttl))
                registry.leases[device.udid] = lease
                try RegistryStore.save(registry, to: paths.registry)
                if request.rename {
                    simctl.rename(device.udid, to: Allocator.lockedName(label: request.label,
                                                                        original: device.name))
                }
                return ClaimResult(udid: device.udid, deviceName: device.name,
                                   reused: false, created: false)
            }

            guard let deviceType = try simctl.preferredDeviceType(from: order),
                  let runtime = try simctl.latestIOSRuntime() else {
                throw AllocatorError.noDeviceAvailable(
                    "no device type or iOS runtime found; active leases: \(registry.leases.count)")
            }
            let name = Allocator.lockedName(label: request.label, original: deviceType.name)
            let udid = try simctl.create(name: name, deviceTypeID: deviceType.id, runtimeID: runtime)
            registry.leases[udid] = Lease(
                label: request.label, agent: request.agent, workdir: request.workdir,
                originalName: deviceType.name, renamed: true, created: true,
                claimedAt: now(), expiresAt: now().addingTimeInterval(request.ttl))
            try RegistryStore.save(registry, to: paths.registry)
            return ClaimResult(udid: udid, deviceName: deviceType.name, reused: false, created: true)
        }
    }

    public func claimDevice(_ request: DeviceClaimRequest) throws -> DeviceClaimResult {
        try withLock {
            var registry = try RegistryStore.load(at: paths.registry)
            _ = reap(&registry, present: try simctl.devices(availableOnly: false))
            let paired = devicectl.devices()
            let matches: (PhysicalDevice) -> Bool = { device in
                guard let wanted = request.device else { return true }
                return device.name == wanted || device.udid.caseInsensitiveCompare(wanted) == .orderedSame
            }

            if let (udid, lease) = registry.devices.first(where: { $0.value.workdir == request.workdir }) {
                let device = paired.first { $0.udid == udid }
                if let wanted = request.device, let device, !matches(device) {
                    throw AllocatorError.alreadyHoldsPhysicalDevice(
                        "this directory already holds \(lease.originalName) — run 'simlease release --physical' before claiming \(wanted)")
                }
                var renewed = lease
                renewed.label = request.label
                renewed.agent = request.agent
                renewed.expiresAt = now().addingTimeInterval(request.ttl)
                registry.devices[udid] = renewed
                try RegistryStore.save(registry, to: paths.registry)
                return DeviceClaimResult(udid: udid, name: lease.originalName,
                                         model: device?.model ?? "?", reused: true,
                                         reachable: device?.reachable ?? false)
            }

            let candidates = Allocator.physicalClaimOrder(paired.filter(matches))
            let free = candidates.filter { registry.devices[$0.udid] == nil }
            // Named claims may take an unreachable device (it may be about to be plugged in);
            // an open claim only takes one it can install on right now.
            let chosen = request.device == nil ? free.first(where: \.reachable) : free.first

            guard let device = chosen else {
                let busy = candidates.compactMap { device in
                    registry.devices[device.udid].map {
                        Allocator.holder($0, name: device.name, now: now())
                    }
                }
                if !busy.isEmpty, request.device != nil || candidates.contains(where: \.reachable) {
                    throw AllocatorError.physicalDeviceBusy(busy.joined(separator: "; "))
                }
                if let wanted = request.device {
                    let names = paired.map(\.name).joined(separator: ", ")
                    throw AllocatorError.noPhysicalDevice(
                        "nothing paired matches '\(wanted)' (paired: \(names.isEmpty ? "none" : names))")
                }
                throw AllocatorError.noPhysicalDevice(
                    paired.isEmpty
                        ? "no iPhone or iPad is paired with this Mac"
                        : "none of the paired devices is reachable — connect or unlock one, or name it with --device")
            }

            registry.devices[device.udid] = Lease(
                label: request.label, agent: request.agent, workdir: request.workdir,
                originalName: device.name, renamed: false, created: false,
                claimedAt: now(), expiresAt: now().addingTimeInterval(request.ttl))
            try RegistryStore.save(registry, to: paths.registry)
            return DeviceClaimResult(udid: device.udid, name: device.name, model: device.model,
                                     reused: false, reachable: device.reachable)
        }
    }

    /// Releases a physical device lease by directory, hardware UDID or label.
    public func releaseDevice(workdir: String?, udid: String?, label: String?) throws -> Lease? {
        try withLock {
            var registry = try RegistryStore.load(at: paths.registry)
            let entry = registry.devices.first { entryUDID, lease in
                if let udid { return entryUDID.caseInsensitiveCompare(udid) == .orderedSame }
                if let label { return lease.label == label }
                return lease.workdir == workdir
            }
            guard let (foundUDID, lease) = entry else { return nil }
            registry.devices.removeValue(forKey: foundUDID)
            try RegistryStore.save(registry, to: paths.registry)
            return lease
        }
    }

    public func renewDevice(workdir: String, ttl: TimeInterval) throws -> Lease? {
        try withLock {
            var registry = try RegistryStore.load(at: paths.registry)
            guard let (udid, lease) = registry.devices.first(where: { $0.value.workdir == workdir }) else {
                return nil
            }
            var renewed = lease
            renewed.expiresAt = now().addingTimeInterval(ttl)
            registry.devices[udid] = renewed
            try RegistryStore.save(registry, to: paths.registry)
            return renewed
        }
    }

    public func release(workdir: String?, udid: String?, label: String?) throws -> Lease? {
        try withLock {
            var registry = try RegistryStore.load(at: paths.registry)
            let entry = registry.leases.first { entryUDID, lease in
                if let udid { return entryUDID == udid }
                if let label { return lease.label == label }
                return lease.workdir == workdir
            }
            guard let (foundUDID, lease) = entry else { return nil }
            let present = Set(((try? simctl.devices(availableOnly: false)) ?? []).map(\.udid))
            freeLease(foundUDID, lease, presentUDIDs: present)
            registry.leases.removeValue(forKey: foundUDID)
            try RegistryStore.save(registry, to: paths.registry)
            return lease
        }
    }

    public func renew(workdir: String, ttl: TimeInterval) throws -> Lease? {
        try withLock {
            var registry = try RegistryStore.load(at: paths.registry)
            guard let (udid, lease) = registry.leases.first(where: { $0.value.workdir == workdir }) else {
                return nil
            }
            var renewed = lease
            renewed.expiresAt = now().addingTimeInterval(ttl)
            registry.leases[udid] = renewed
            try RegistryStore.save(registry, to: paths.registry)
            return renewed
        }
    }

    public func gc() throws -> [String] {
        try withLock {
            var registry = try RegistryStore.load(at: paths.registry)
            let freed = reap(&registry, present: try simctl.devices(availableOnly: false))
            if !freed.isEmpty { try RegistryStore.save(registry, to: paths.registry) }
            return freed
        }
    }

    public func inventory() throws -> Inventory {
        let registry = try RegistryStore.load(at: paths.registry)
        let devices = (try? simctl.devices(availableOnly: false)) ?? []
        var states: [String: String] = [:]
        for device in devices { states[device.udid] = device.state }
        let leased = registry.leases
            .sorted { $0.value.claimedAt < $1.value.claimedAt }
            .map { LeasedDevice(udid: $0.key, lease: $0.value, state: states[$0.key]) }
        let free = claimOrder(devices.filter { $0.isAvailable && registry.leases[$0.udid] == nil })
        let paired = devicectl.devices()
        let leasedPhysical = registry.devices
            .sorted { $0.value.claimedAt < $1.value.claimedAt }
            .map { entry in
                LeasedPhysicalDevice(udid: entry.key, lease: entry.value,
                                     device: paired.first { $0.udid == entry.key })
            }
        let freePhysical = Allocator.physicalClaimOrder(paired.filter { registry.devices[$0.udid] == nil })
        return Inventory(schema: registry.schema, leased: leased, free: free,
                         leasedPhysical: leasedPhysical, freePhysical: freePhysical)
    }

    public func status() throws -> [LeasedDevice] {
        try inventory().leased
    }
}
