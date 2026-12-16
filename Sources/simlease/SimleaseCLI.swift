import ArgumentParser
import Foundation
import SimLeaseCore

func stderrPrint(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func currentWorkdir() -> String {
    let git = try? ShellRunner().run(["git", "rev-parse", "--show-toplevel"])
    if let git, git.status == 0 {
        let path = git.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !path.isEmpty { return path }
    }
    return FileManager.default.currentDirectoryPath
}

func defaultLabel() -> String {
    let git = try? ShellRunner().run(["git", "rev-parse", "--abbrev-ref", "HEAD"])
    if let git, git.status == 0 {
        let branch = git.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !branch.isEmpty, branch != "HEAD" { return branch }
    }
    return URL(fileURLWithPath: currentWorkdir()).lastPathComponent
}

func defaultAgent() -> String {
    let env = ProcessInfo.processInfo.environment
    if let explicit = env["SIMLEASE_AGENT"] { return explicit }
    if env["CLAUDECODE"] != nil || env["CLAUDE_CODE"] != nil { return "claude-code" }
    if env.keys.contains(where: { $0.hasPrefix("CODEX") }) { return "codex" }
    return env["USER"] ?? "unknown"
}

func parseTTL(_ raw: String) throws -> TimeInterval {
    let value = raw.lowercased()
    if value.hasSuffix("h"), let hours = Double(value.dropLast()) { return hours * 3600 }
    if value.hasSuffix("m"), let minutes = Double(value.dropLast()) { return minutes * 60 }
    if value.hasSuffix("s"), let seconds = Double(value.dropLast()) { return seconds }
    if let seconds = Double(value) { return seconds }
    throw ValidationError("invalid --ttl '\(raw)' (use 7200, 30s, 90m or 2h)")
}

/// "com.apple.CoreSimulator.SimRuntime.iOS-26-0" -> "iOS 26.0"
func runtimeLabel(_ runtime: String) -> String {
    let short = runtime.components(separatedBy: ".").last ?? runtime
    guard let dash = short.firstIndex(of: "-") else { return short }
    return short[..<dash] + " " + short[short.index(after: dash)...].replacingOccurrences(of: "-", with: ".")
}

func remaining(_ lease: Lease, now: Date = Date()) -> String {
    remainingUntil(lease.expiresAt, now: now)
}

func remainingUntil(_ expiresAt: Date, now: Date = Date()) -> String {
    let seconds = Int(expiresAt.timeIntervalSince(now))
    if seconds <= 0 { return "expired" }
    return seconds >= 3600 ? "\(seconds / 3600)h \(seconds % 3600 / 60)m left" : "\(seconds / 60)m left"
}

/// Prints a value as JSON on stdout, matching the registry's snake_case + ISO-8601 so the
/// forwarding client decodes it the same way it decodes the registry.
func emitJSON<T: Encodable>(_ value: T) {
    if let data = try? RegistryStore.encoder.encode(value),
       let string = String(data: data, encoding: .utf8) {
        print(string)
    }
}

@main
struct Simlease: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "simlease",
        abstract: "Lease iOS simulators and physical devices to AI agents — locks, task names and TTLs.",
        subcommands: [Claim.self, Release.self, Renew.self, Status.self, GC.self, FocusCommand.self, AudioCommand.self, ConfigCommand.self],
        defaultSubcommand: Claim.self)
}

struct ConfigCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Show or set cross-machine settings (the physical-device-lease authority).")

    @Option(help: "Set the Mac that arbitrates physical device leases (an ssh host like 'jayson-mini'); \"\" clears it.")
    var authority: String?

    @Option(help: "How to invoke simlease on the authority if it isn't on the default PATH there.")
    var remoteCommand: String?

    func run() throws {
        var config = Config.load()
        if authority != nil || remoteCommand != nil {
            if let authority { config.authorityHost = authority.isEmpty ? nil : authority }
            if let remoteCommand, !remoteCommand.isEmpty { config.remoteCommand = remoteCommand }
            try config.save()
        }
        let me = Config.localHost()
        print("this Mac:   \(me)")
        if let host = config.authorityHost, !host.isEmpty {
            let role = config.isAuthority(me: me) ? "  ← this Mac is the authority" : "  (forwarding physical claims here)"
            print("authority:  \(host)\(role)")
            print("remote cmd: \(config.remoteCommand)")
        } else {
            print("authority:  none — physical leases stay local to this Mac")
        }
    }
}

struct Claim: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "claim", abstract: "Claim or reuse a simulator (or, with --physical, a device) for this directory.")

    @Option(help: "Task label shown in the simulator window title (default: git branch).")
    var label: String?

    @Option(help: "Agent name recorded in the lease (default: detected from env).")
    var agent: String?

    @Option(help: "Exact device name to claim, e.g. 'iPhone 17 Pro'. With --physical, a device name or hardware UDID.")
    var device: String?

    @Flag(help: "Claim a physical iPhone or iPad paired with this Mac instead of a simulator. Prints its hardware UDID.")
    var physical = false

    @Option(help: "With --physical: if the device is leased elsewhere, wait up to this long (e.g. 10m) for it to free up.")
    var wait: String?

    @Option(help: "Lease duration: 7200, 90m or 2h (default 2h).")
    var ttl: String = "2h"

    @Flag(help: "Do not rename the simulator.")
    var noRename = false

    @Flag(help: "Print the full lease as JSON instead of just the UDID.")
    var json = false

    @Flag(help: "Do not boot the simulator after claiming (its audio isn't routed either).")
    var noBoot = false

    @Flag(help: "Play this simulator's audio on the Mac. Leases start muted (audio routed to BlackHole 2ch); this sticks to the lease until `simlease audio off`.")
    var audible = false

    @Flag(help: "With --physical: lease on this Mac's own registry, ignoring the configured authority.")
    var forceLocal = false

    // Set by the authority when it serves a claim forwarded from another Mac.
    @Option(help: .hidden) var originHost: String?
    @Option(help: .hidden) var originWorkdir: String?
    @Flag(help: .hidden) var devicesStdin = false

    func validate() throws {
        if !physical, wait != nil { throw ValidationError("--wait only applies to --physical claims") }
        if physical, audible { throw ValidationError("--audible only applies to simulators") }
        if physical, noRename { throw ValidationError("--no-rename doesn't apply to --physical — devices are never renamed") }
    }

    func run() throws {
        if physical { return try claimPhysical() }
        let request = ClaimRequest(
            label: label ?? defaultLabel(), agent: agent ?? defaultAgent(),
            workdir: currentWorkdir(), deviceName: device,
            ttl: try parseTTL(ttl), rename: !noRename, audible: audible ? true : nil)
        let result = try Allocator().claim(request)
        let verb = result.created ? "Created" : (result.reused ? "Reusing" : "Assigned")
        stderrPrint("🔒 \(verb) \(result.deviceName) (\(result.udid.prefix(8))) for \"\(request.label)\"")
        if !noBoot {
            Simctl().boot(result.udid)
            reportAudio(SimAudio().apply(result.udid, audible: result.audible), quietWhenMuted: result.reused)
        }
        if json {
            print(#"{"udid": "\#(result.udid)", "device": "\#(result.deviceName)", "label": "\#(request.label)", "reused": \#(result.reused), "created": \#(result.created), "audible": \#(result.audible)}"#)
        } else {
            print(result.udid)
        }
    }
}

extension Claim {
    func claimPhysical() throws {
        let config = Config.load()
        let me = Config.localHost()
        // `--origin-host` means the authority is serving a claim forwarded from that Mac.
        let servingRemote = originHost != nil
        // We touch the local registry when we're the authority, when forced, or when
        // serving a forwarded claim. Otherwise the claim is forwarded to the authority.
        let actLocally = servingRemote || forceLocal || config.isAuthority(me: me)

        let request = DeviceClaimRequest(
            label: label ?? defaultLabel(), agent: agent ?? defaultAgent(),
            workdir: originWorkdir ?? currentWorkdir(), device: device,
            ttl: try parseTTL(ttl), host: servingRemote ? originHost : nil)

        func attempt() throws -> DeviceClaimResult {
            if actLocally {
                let devices = devicesStdin ? Claim.readDevicesFromStdin() : nil
                return try Allocator(localHost: me).claimDevice(request, devices: devices)
            }
            // Client: discover our own reachable devices, let the authority arbitrate them.
            let discovered = Devicectl().wokenDevices()
            return try RemoteAuthority(config: config, me: me).claimDevice(request, devices: discovered)
        }

        // The client waits for a busy device; the authority serving a claim answers once.
        let waitSeconds = servingRemote ? 0 : (try wait.map(parseTTL) ?? 0)
        let deadline = Date().addingTimeInterval(waitSeconds)
        var announced = false
        let result: DeviceClaimResult
        do {
            while true {
                do { result = try attempt(); break }
                catch AllocatorError.physicalDeviceBusy(let detail) where Date() < deadline {
                    if !announced {
                        stderrPrint("⏳ \(detail) — waiting up to \(wait ?? "")")
                        announced = true
                    }
                    Thread.sleep(forTimeInterval: 5)
                }
            }
        } catch let error as AllocatorError where json {
            // Forwarded claims always pass --json: hand the authority's verdict back as
            // JSON (busy is retryable on the client) instead of a human message.
            emitJSON(RemoteClaimResponse(error: error.jsonKind, detail: error.description))
            throw ExitCode(1)
        }

        if json {
            emitJSON(RemoteClaimResponse(
                udid: result.udid, device: result.name, model: result.model,
                reused: result.reused, reachable: result.reachable, host: request.host ?? me))
            return
        }
        let verb = result.reused ? "Reusing" : "Assigned"
        let via = actLocally ? "" : " via \(config.authorityHost ?? "authority")"
        stderrPrint("📱 \(verb) \(result.name) (\(result.model)) for \"\(request.label)\"\(via)")
        if !result.reachable {
            stderrPrint("simlease: \(result.name) isn't reachable right now — connect or unlock it before installing")
        }
        print(result.udid)
    }

    static func readDevicesFromStdin() -> [PhysicalDevice] {
        let data = FileHandle.standardInput.readDataToEndOfFile()
        return (try? JSONDecoder().decode([PhysicalDevice].self, from: data)) ?? []
    }
}

struct Release: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "release", abstract: "Release this directory's simulator and physical device.")

    @Option(help: "Release by UDID instead of the current directory.")
    var udid: String?

    @Option(help: "Release by task label instead of the current directory.")
    var label: String?

    @Flag(help: "Release only the physical device lease.")
    var physical = false

    @Flag(help: "Release only the simulator lease.")
    var simulator = false

    @Flag(help: "Release the physical lease on this Mac's own registry, not the authority's.")
    var forceLocal = false

    // Set by the authority when it serves a release forwarded from another Mac.
    @Option(help: .hidden) var originHost: String?
    @Option(help: .hidden) var originWorkdir: String?
    @Flag(help: .hidden) var json = false

    func validate() throws {
        if physical && simulator { throw ValidationError("--physical and --simulator are mutually exclusive") }
    }

    func run() throws {
        let config = Config.load()
        let me = Config.localHost()
        let servingRemote = originHost != nil
        let actLocally = servingRemote || forceLocal || config.isAuthority(me: me)
        let allocator = Allocator(localHost: me)
        let byDirectory = (udid == nil && label == nil)
        let workdir = byDirectory ? (originWorkdir ?? currentWorkdir()) : nil

        // Simulators live on this Mac; the authority never releases them on another's behalf.
        var simLease: Lease?
        if !physical, !servingRemote {
            simLease = try allocator.release(workdir: workdir, udid: udid, label: label)
        }

        // The physical lease lives on the authority unless we are it (or forced/serving).
        var deviceLease: Lease?
        var remote: RemoteReleaseResponse?
        if !simulator {
            if actLocally {
                deviceLease = try allocator.releaseDevice(
                    host: servingRemote ? originHost : me, workdir: workdir, udid: udid, label: label)
            } else {
                remote = try RemoteAuthority(config: config, me: me)
                    .releaseDevice(workdir: workdir, udid: udid, label: label)
            }
        }

        if json {   // the authority answering a forwarded release
            emitJSON(RemoteReleaseResponse(released: deviceLease != nil,
                                           device: deviceLease?.originalName, label: deviceLease?.label))
            return
        }

        var released = false
        if let simLease { stderrPrint("🧹 Released \(simLease.originalName) (\"\(simLease.label)\")"); released = true }
        if let deviceLease { stderrPrint("🧹 Released 📱 \(deviceLease.originalName) (\"\(deviceLease.label)\")"); released = true }
        if let remote, remote.released {
            stderrPrint("🧹 Released 📱 \(remote.device ?? "device") (\"\(remote.label ?? "")\") on \(config.authorityHost ?? "authority")")
            released = true
        }
        if !released { stderrPrint(config.nothingToReleaseMessage(me: me, checkedAuthority: remote != nil)) }
    }
}

struct Renew: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "renew", abstract: "Extend this directory's simulator and device leases.")

    @Option(help: "New lease duration: 7200, 90m or 2h (default 2h).")
    var ttl: String = "2h"

    @Flag(help: "Renew the physical lease on this Mac's own registry, not the authority's.")
    var forceLocal = false

    // Set by the authority when it serves a renew forwarded from another Mac.
    @Option(help: .hidden) var originHost: String?
    @Option(help: .hidden) var originWorkdir: String?
    @Flag(help: .hidden) var json = false

    func run() throws {
        let config = Config.load()
        let me = Config.localHost()
        let servingRemote = originHost != nil
        let actLocally = servingRemote || forceLocal || config.isAuthority(me: me)
        let allocator = Allocator(localHost: me)
        let workdir = originWorkdir ?? currentWorkdir()
        let duration = try parseTTL(ttl)

        let simulator = servingRemote ? nil : try allocator.renew(workdir: workdir, ttl: duration)

        var device: Lease?
        var remote: RemoteRenewResponse?
        if actLocally {
            device = try allocator.renewDevice(host: servingRemote ? originHost : me, workdir: workdir, ttl: duration)
        } else {
            remote = try RemoteAuthority(config: config, me: me).renewDevice(workdir: workdir, ttl: duration)
        }

        if json {   // the authority answering a forwarded renew
            emitJSON(RemoteRenewResponse(renewed: device != nil,
                                         device: device?.originalName, expiresAt: device?.expiresAt))
            return
        }

        if let simulator { stderrPrint("🔒 Renewed \"\(simulator.label)\" — \(remaining(simulator))") }
        if let device { stderrPrint("📱 Renewed \(device.originalName) — \(remaining(device))") }
        if let remote, remote.renewed {
            let left = remote.expiresAt.map { " — \(remainingUntil($0))" } ?? ""
            stderrPrint("📱 Renewed \(remote.device ?? "device") on \(config.authorityHost ?? "authority")\(left)")
        }
        if simulator == nil, device == nil, !(remote?.renewed ?? false) {
            stderrPrint("simlease: no lease for this directory — run 'simlease claim'")
            throw ExitCode(1)
        }
    }
}

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status", abstract: "Show leased simulators and devices, and the free ones left in the pool.")

    @Flag(help: "Print the leases and the free pool as JSON.")
    var json = false

    @Flag(name: .customLong("leased"), help: "Show only leased simulators.")
    var leasedOnly = false

    @Flag(name: .customLong("available"), help: "Show only unleased, available simulators.")
    var availableOnly = false

    @Flag(help: "Show only this Mac's own registry, not the authority's device leases.")
    var forceLocal = false

    var showsLeased: Bool { !availableOnly }
    var showsAvailable: Bool { !leasedOnly }

    func validate() throws {
        if leasedOnly && availableOnly {
            throw ValidationError("--leased and --available are mutually exclusive")
        }
    }

    func run() throws {
        let config = Config.load()
        let me = Config.localHost()
        var inventory = try Allocator(localHost: me).inventory()
        // On a client, physical leases live on the authority. Pull them in and recompute
        // the free pool against this Mac's reachable devices, so status tells the truth
        // about which Mac holds the phone.
        if !forceLocal, !config.isAuthority(me: me) {
            do {
                let leases = try RemoteAuthority(config: config, me: me).deviceLeases()
                inventory = Status.mergingRemoteDevices(into: inventory, leases: leases, devicectl: Devicectl())
            } catch {
                if !json {
                    stderrPrint("simlease: couldn't reach authority \(config.authorityHost ?? "") — showing local device leases only")
                }
            }
        }
        if json {
            print(try StatusJSON(inventory, leased: showsLeased, available: showsAvailable).encoded())
            return
        }
        if showsLeased {
            if inventory.leased.isEmpty {
                print("leased (0) — no simulators leased")
            } else {
                print("leased (\(inventory.leased.count))")
                for row in inventory.leased {
                    let state = row.state ?? "missing"
                    let sound = row.lease.isAudible ? "  🔊" : ""
                    print("  \(row.lease.label)  —  \(row.lease.originalName) [\(state)]  \(row.lease.agent)  \(remaining(row.lease))\(sound)")
                    print("      \(row.udid)  \(row.lease.workdir)")
                }
            }
        }
        if showsLeased && showsAvailable { print("") }
        if showsAvailable {
            if inventory.free.isEmpty {
                print("available (0) — the next claim creates a new simulator")
            } else {
                print("available (\(inventory.free.count))")
                for (index, device) in inventory.free.enumerated() {
                    let next = index == 0 ? "  ← next claim" : ""
                    print("  \(device.name) [\(device.state)]  \(runtimeLabel(device.runtime))\(next)")
                    print("      \(device.udid)")
                }
            }
        }
        printPhysical(inventory, localHost: me)
    }

    /// Builds the physical sections from the authority's leases (keyed by hardware UDID)
    /// and this Mac's reachable devices, so a client sees every Mac's holds and a free
    /// pool it could actually install on.
    static func mergingRemoteDevices(into inventory: Inventory, leases: [String: Lease],
                                     devicectl: Devicectl) -> Inventory {
        let paired = devicectl.devices()
        let leased = leases
            .sorted { $0.value.claimedAt < $1.value.claimedAt }
            .map { entry in LeasedPhysicalDevice(udid: entry.key, lease: entry.value,
                                                 device: paired.first { $0.udid == entry.key }) }
        let leasedUDIDs = Set(leases.keys)
        let free = Allocator.physicalClaimOrder(paired.filter { !leasedUDIDs.contains($0.udid) })
        return Inventory(schema: inventory.schema, leased: inventory.leased, free: inventory.free,
                         leasedPhysical: leased, freePhysical: free)
    }

    /// Only shown on Macs that have physical devices paired or leased.
    func printPhysical(_ inventory: Inventory, localHost: String) {
        guard !inventory.leasedPhysical.isEmpty || !inventory.freePhysical.isEmpty else { return }
        if showsLeased {
            print("")
            print("devices leased (\(inventory.leasedPhysical.count))")
            for row in inventory.leasedPhysical {
                let state = row.device.map { $0.reachable ? "connected" : "unreachable" } ?? "unpaired"
                // Name the Mac that holds it when it isn't this one.
                let onMac = (row.lease.host.map { $0.caseInsensitiveCompare(localHost) != .orderedSame } ?? false)
                    ? "  @\(row.lease.host!)" : ""
                print("  \(row.lease.label)  —  📱 \(row.lease.originalName) [\(state)]  \(row.lease.agent)  \(remaining(row.lease))\(onMac)")
                print("      \(row.udid)  \(row.lease.workdir)")
            }
        }
        if showsAvailable {
            print("")
            print("devices available (\(inventory.freePhysical.count))")
            for (index, device) in inventory.freePhysical.enumerated() {
                let next = index == 0 && device.reachable ? "  ← next claim --physical" : ""
                let state = device.reachable ? "connected" : "unreachable"
                print("  📱 \(device.name) [\(state)]  \(device.model) · iOS \(device.osVersion)\(next)")
                print("      \(device.udid)")
            }
        }
    }
}

/// Machine-readable `status --json`: the registry plus the free pool, in claim order.
struct StatusJSON: Encodable {
    struct FreeDevice: Encodable {
        let udid: String
        let name: String
        let state: String
        let runtime: String
    }

    struct FreePhysicalDevice: Encodable {
        let udid: String
        let name: String
        let model: String
        let osVersion: String
        let reachable: Bool
    }

    let schema: Int
    let leases: [String: Lease]?
    let available: [FreeDevice]?
    let deviceLeases: [String: Lease]?
    let availableDevices: [FreePhysicalDevice]?

    init(_ inventory: Inventory, leased: Bool, available: Bool) {
        self.schema = inventory.schema
        self.deviceLeases = leased
            ? Dictionary(uniqueKeysWithValues: inventory.leasedPhysical.map { ($0.udid, $0.lease) })
            : nil
        self.availableDevices = available
            ? inventory.freePhysical.map {
                FreePhysicalDevice(udid: $0.udid, name: $0.name, model: $0.model,
                                   osVersion: $0.osVersion, reachable: $0.reachable)
            }
            : nil
        self.leases = leased
            ? Dictionary(uniqueKeysWithValues: inventory.leased.map { ($0.udid, $0.lease) })
            : nil
        self.available = available
            ? inventory.free.map {
                FreeDevice(udid: $0.udid, name: $0.name, state: $0.state, runtime: $0.runtime)
            }
            : nil
    }

    func encoded() throws -> String {
        String(data: try RegistryStore.encoder.encode(self), encoding: .utf8) ?? "{}"
    }
}

struct GC: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "gc", abstract: "Reap expired leases and dead workdirs.")

    func run() throws {
        let freed = try Allocator().gc()
        stderrPrint("simlease: freed \(freed.count) lease\(freed.count == 1 ? "" : "s")")
    }
}

struct FocusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "focus", abstract: "Bring a leased simulator's window to the front.")

    @Argument(help: "Lease label or UDID (omit for this directory's sim).")
    var target: String?

    func run() throws {
        let rows = try Allocator().status()
        let workdir = currentWorkdir()
        let match = rows.first { row in
            guard let target else { return row.lease.workdir == workdir }
            return row.udid == target || row.lease.label == target
        }
        guard let match else {
            stderrPrint("simlease: no matching lease")
            throw ExitCode(1)
        }
        let title = match.lease.renamed
            ? Allocator.lockedName(label: match.lease.label, original: match.lease.originalName)
            : match.lease.originalName
        Focus.bringToFront(udid: match.udid, deviceDisplayName: title)
    }
}

/// Tells the human where a simulator's audio went. A routine mute on a re-claim stays
/// quiet, since agents re-claim before every build.
func reportAudio(_ outcome: SimAudio.Outcome, quietWhenMuted: Bool = false) {
    switch outcome {
    case .muted:
        if !quietWhenMuted { stderrPrint("🔇 Audio muted (routed to \(SimAudio.muteOutput() ?? "?"))") }
    case .audible:
        if SimAudio.muteOutput() != nil { stderrPrint("🔊 Audio plays on this Mac's default output") }
    case .muteDeviceMissing(let uid):
        stderrPrint("simlease: \(uid) isn't an audio output on this Mac, so simulator audio still plays on the speakers. Install BlackHole (brew install blackhole-2ch), or set SIMLEASE_MUTE_OUTPUT.")
    case .failed(let message):
        stderrPrint("simlease: couldn't route simulator audio (non-fatal): \(message)")
    }
}

struct AudioCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "audio",
        abstract: "Play a leased simulator's audio on the Mac (on), mute it (off), or show its route.",
        discussion: """
            Leased simulators start muted: their audio goes to BlackHole 2ch, since \
            simulator audio makes the Mac's speakers pop. The setting sticks to the lease, \
            so later claims from the same directory keep it. SIMLEASE_MUTE_OUTPUT picks \
            another mute device by UID; set it empty to leave audio alone.
            """)

    enum Mode: String, ExpressibleByArgument, CaseIterable {
        case on, off, status
    }

    @Argument(help: "on, off or status (default status).")
    var mode: Mode = .status

    @Argument(help: "Lease label or UDID (omit for this directory's sim).")
    var target: String?

    func run() throws {
        let allocator = Allocator()
        let workdir = currentWorkdir()
        let match = try allocator.status().first { row in
            guard let target else { return row.lease.workdir == workdir }
            return row.udid == target || row.lease.label == target
        }
        guard let match else {
            stderrPrint("simlease: no matching simulator lease")
            throw ExitCode(1)
        }
        let audio = SimAudio()
        switch mode {
        case .status:
            let setting = match.lease.isAudible ? "audible" : "muted"
            print("\(match.lease.label): \(setting) — output \(audio.currentRoute(match.udid) ?? "unknown (not booted?)")")
        case .on, .off:
            let audible = mode == .on
            try allocator.setAudible(audible, udid: match.udid)
            guard match.state == "Booted" else {
                stderrPrint("simlease: \(match.lease.label) is \(audible ? "audible" : "muted") from its next claim (it isn't booted)")
                return
            }
            reportAudio(audio.apply(match.udid, audible: audible))
        }
    }
}
