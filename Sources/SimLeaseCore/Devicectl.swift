import Foundation

/// A paired iPhone or iPad, as `devicectl` reports it.
/// Codable so a client can ship its reachable devices to the authority, which runs
/// the same selection against the client's view rather than its own paired devices.
public struct PhysicalDevice: Equatable, Codable {
    /// Hardware UDID — what `xcodebuild -destination id=` and `devicectl --device` take.
    public let udid: String
    public let name: String
    /// "iPhone 17 Pro"
    public let model: String
    /// "iPhone" or "iPad"
    public let family: String
    public let osVersion: String
    /// Reachable now (tunnel up, cabled, or seen on the local network) — not just paired.
    public let reachable: Bool

    public init(udid: String, name: String, model: String, family: String,
                osVersion: String, reachable: Bool) {
        self.udid = udid
        self.name = name
        self.model = model
        self.family = family
        self.osVersion = osVersion
        self.reachable = reachable
    }
}

public struct Devicectl {
    let runner: ProcessRunner

    public init(runner: ProcessRunner = ShellRunner()) {
        self.runner = runner
    }

    /// Paired physical iOS devices. Empty when devicectl is missing or fails —
    /// a Mac without Xcode 15+ simply has no devices to lease.
    public func devices() -> [PhysicalDevice] {
        guard let result = try? runner.run(["xcrun", "devicectl", "list", "devices", "--json-output", "-", "-q"]),
              result.status == 0 else { return [] }
        return Devicectl.parse(Data(result.stdout.utf8))
    }

    /// Paired devices for a claim, after waking any that aren't reachable yet.
    /// A Wi-Fi device's tunnel drops when idle, leaving it "available (paired)"
    /// though an install would bring it straight back; one request to each such
    /// device (in parallel, `timeout` seconds at most) reopens the tunnel, and the
    /// devices are listed again. Status listings skip this: it can take seconds.
    public func wokenDevices(timeout: Int = 10) -> [PhysicalDevice] {
        let listed = devices()
        let asleep = listed.filter { !$0.reachable }.map(\.udid)
        guard !asleep.isEmpty else { return listed }
        DispatchQueue.concurrentPerform(iterations: asleep.count) { index in
            _ = try? runner.run(["xcrun", "devicectl", "--timeout", String(timeout), "-q",
                                 "device", "info", "details", "--device", asleep[index]])
        }
        return devices()
    }

    static func parse(_ data: Data) -> [PhysicalDevice] {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let list = (json["result"] as? [String: Any])?["devices"] as? [[String: Any]] ?? []
        return list.compactMap { entry in
            let hardware = entry["hardwareProperties"] as? [String: Any] ?? [:]
            let properties = entry["deviceProperties"] as? [String: Any] ?? [:]
            let connection = entry["connectionProperties"] as? [String: Any] ?? [:]
            guard hardware["reality"] as? String == "physical",
                  hardware["platform"] as? String == "iOS",
                  let udid = hardware["udid"] as? String else { return nil }
            let tunnel = connection["tunnelState"] as? String
            let transport = connection["transportType"] as? String
            let seen = !(connection["localHostnames"] as? [String] ?? []).isEmpty
            return PhysicalDevice(
                udid: udid,
                name: properties["name"] as? String ?? "?",
                model: hardware["marketingName"] as? String ?? hardware["deviceType"] as? String ?? "?",
                family: hardware["deviceType"] as? String ?? "?",
                osVersion: properties["osVersionNumber"] as? String ?? "?",
                reachable: tunnel == "connected" || transport == "wired" || seen)
        }
        .sorted { $0.udid < $1.udid }
    }
}
