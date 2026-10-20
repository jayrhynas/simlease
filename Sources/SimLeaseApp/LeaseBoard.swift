import Foundation
import SimLeaseCore

struct BoardRow: Identifiable {
    let id: String
    let lease: Lease
    let booted: Bool
    let expired: Bool
}

/// An unleased simulator anyone (or the next claim) can take.
struct FreeRow: Identifiable {
    let id: String
    let name: String
    let runtime: String
    let booted: Bool
}

/// A leased iPhone or iPad.
struct DeviceRow: Identifiable {
    let id: String
    let lease: Lease
    let reachable: Bool
    let expired: Bool
}

/// A paired iPhone or iPad nobody holds.
struct FreeDeviceRow: Identifiable {
    let id: String
    let name: String
    let model: String
    let reachable: Bool
}

@MainActor
final class LeaseBoard: ObservableObject {
    @Published var rows: [BoardRow] = []
    @Published var free: [FreeRow] = []
    @Published var devices: [DeviceRow] = []
    @Published var freeDevices: [FreeDeviceRow] = []
    private var timer: Timer?
    private var gcTimer: Timer?
    private var watcher: DispatchSourceFileSystemObject?

    init() {
        refresh()
        watchRegistry()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        autoGC()
        gcTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.autoGC() }
        }
    }

    func autoGC() {
        Task.detached(priority: .utility) {
            _ = try? Allocator().gc()
        }
    }

    func refresh() {
        let inventory = try? Allocator().inventory()
        let now = Date()
        rows = (inventory?.leased ?? []).map { row in
            BoardRow(id: row.udid, lease: row.lease,
                     booted: row.state == "Booted", expired: row.lease.expiresAt < now)
        }
        free = (inventory?.free ?? []).map { device in
            FreeRow(id: device.udid, name: device.name,
                    runtime: LeaseBoard.runtimeLabel(device.runtime),
                    booted: device.state == "Booted")
        }
        devices = (inventory?.leasedPhysical ?? []).map { row in
            DeviceRow(id: row.udid, lease: row.lease,
                      reachable: row.device?.reachable ?? false, expired: row.lease.expiresAt < now)
        }
        freeDevices = (inventory?.freePhysical ?? []).map { device in
            FreeDeviceRow(id: device.udid, name: device.name, model: device.model,
                          reachable: device.reachable)
        }
    }

    /// "com.apple.CoreSimulator.SimRuntime.iOS-26-0" -> "iOS 26.0"
    static func runtimeLabel(_ runtime: String) -> String {
        let short = runtime.components(separatedBy: ".").last ?? runtime
        guard let dash = short.firstIndex(of: "-") else { return short }
        return short[..<dash] + " " + short[short.index(after: dash)...]
            .replacingOccurrences(of: "-", with: ".")
    }

    private func watchRegistry() {
        let url = SimLeasePaths.default().registry.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in self?.refresh() }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
    }

    func focus(_ row: BoardRow) {
        let title = row.lease.renamed
            ? Allocator.lockedName(label: row.lease.label, original: row.lease.originalName)
            : row.lease.originalName
        Focus.bringToFront(udid: row.id, deviceDisplayName: title)
    }

    func focus(_ row: FreeRow) {
        Focus.bringToFront(udid: row.id, deviceDisplayName: row.name)
    }

    func boot(_ row: FreeRow) {
        offMainThenRefresh { Simctl().boot(row.id) }
    }

    func shutdown(_ row: FreeRow) {
        offMainThenRefresh { Simctl().shutdown(row.id) }
    }

    /// simctl calls block for a second or two — keep them off the menu's thread.
    private func offMainThenRefresh(_ work: @escaping @Sendable () -> Void) {
        Task {
            await Task.detached(priority: .utility, operation: work).value
            refresh()
        }
    }

    func release(_ row: BoardRow) {
        _ = try? Allocator().release(workdir: nil, udid: row.id, label: nil)
        refresh()
    }

    func release(_ row: DeviceRow) {
        _ = try? Allocator().releaseDevice(workdir: nil, udid: row.id, label: nil)
        refresh()
    }

    func runGC() {
        _ = try? Allocator().gc()
        refresh()
    }
}
