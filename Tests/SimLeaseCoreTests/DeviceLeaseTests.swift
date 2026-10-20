import XCTest
@testable import SimLeaseCore

final class DeviceLeaseTests: XCTestCase {
    var dir: URL!
    var runner: FakeRunner!
    var now: Date!

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        runner = FakeRunner()
        now = Date(timeIntervalSince1970: 2_000_000)
        stubPhysical([
            ("PHONE", "Jay's iPhone", "iPhone", "connected"),
            ("PAD", "Jay's iPad", "iPad", "connected"),
            ("OLD", "Jay's iPhone 13", "iPhone", "disconnected"),
        ])
    }

    /// (udid, name, family, tunnelState); also lists a simulator, which must be ignored.
    func stubPhysical(_ devices: [(String, String, String, String)]) {
        let items = devices.map {
            #"""
            {"identifier": "core-\#($0.0)",
             "hardwareProperties": {"udid": "\#($0.0)", "platform": "iOS", "reality": "physical",
                                    "deviceType": "\#($0.2)", "marketingName": "\#($0.2) Pro"},
             "deviceProperties": {"name": "\#($0.1)", "osVersionNumber": "27.2"},
             "connectionProperties": {"tunnelState": "\#($0.3)", "transportType": "localNetwork"}}
            """#
        } + [#"""
            {"identifier": "SIM",
             "hardwareProperties": {"udid": "SIM", "platform": "iOS", "reality": "simulated", "deviceType": "iPhone"},
             "deviceProperties": {"name": "iPhone 18 Pro"},
             "connectionProperties": {"tunnelState": "connected"}}
            """#]
        let json = #"{"result": {"devices": [\#(items.joined(separator: ","))]}}"#
        runner.setResponse("xcrun devicectl list devices",
                           ProcessResult(status: 0, stdout: json, stderr: ""))
    }

    func makeAllocator() -> Allocator {
        Allocator(
            simctl: Simctl(runner: runner), devicectl: Devicectl(runner: runner),
            paths: SimLeasePaths(
                registry: dir.appendingPathComponent("registry.json"),
                lock: dir.appendingPathComponent("lock")),
            now: { self.now })
    }

    func wt(_ name: String) -> String {
        let path = dir.appendingPathComponent(name).path
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func req(_ label: String, workdir: String, device: String? = nil) -> DeviceClaimRequest {
        DeviceClaimRequest(label: label, agent: "claude-code", workdir: workdir, device: device, ttl: 7200)
    }

    func loadRegistry() throws -> Registry {
        try RegistryStore.load(at: dir.appendingPathComponent("registry.json"))
    }

    func testParseKeepsOnlyPhysicalDevicesAndReadsReachability() {
        let devices = Devicectl(runner: runner).devices()
        XCTAssertEqual(devices.map(\.udid), ["OLD", "PAD", "PHONE"])
        XCTAssertEqual(devices.first { $0.udid == "PHONE" },
                       PhysicalDevice(udid: "PHONE", name: "Jay's iPhone", model: "iPhone Pro",
                                      family: "iPhone", osVersion: "27.2", reachable: true))
        XCTAssertFalse(devices.first { $0.udid == "OLD" }!.reachable)
    }

    func testDevicectlFailureMeansNoDevices() {
        runner.setResponse("xcrun devicectl list devices", ProcessResult(status: 1, stdout: "", stderr: "no xcode"))
        XCTAssertEqual(Devicectl(runner: runner).devices(), [])
    }

    func testClaimTakesReachableIPhoneFirstWithoutRenaming() throws {
        let result = try makeAllocator().claimDevice(req("APP-1", workdir: wt("wt-a")))
        XCTAssertEqual(result.udid, "PHONE")
        XCTAssertTrue(result.reachable)
        XCTAssertFalse(result.reused)
        let registry = try loadRegistry()
        XCTAssertEqual(registry.schema, 2)
        XCTAssertEqual(registry.devices["PHONE"]?.label, "APP-1")
        XCTAssertTrue(registry.leases.isEmpty)
        XCTAssertFalse(runner.calls.contains { $0.contains("rename") })
    }

    func testClaimIsStickyPerWorkdir() throws {
        let alloc = makeAllocator()
        _ = try alloc.claimDevice(req("APP-1", workdir: wt("wt-a")))
        now = now.addingTimeInterval(3600)
        let again = try alloc.claimDevice(req("APP-1b", workdir: wt("wt-a")))
        XCTAssertEqual(again.udid, "PHONE")
        XCTAssertTrue(again.reused)
        XCTAssertEqual(try loadRegistry().devices["PHONE"]?.expiresAt, now.addingTimeInterval(7200))
        XCTAssertEqual(try loadRegistry().devices["PHONE"]?.label, "APP-1b")
    }

    func testSecondWorkdirGetsNextReachableDeviceThenBusy() throws {
        let alloc = makeAllocator()
        _ = try alloc.claimDevice(req("APP-1", workdir: wt("wt-a")))
        XCTAssertEqual(try alloc.claimDevice(req("APP-2", workdir: wt("wt-b"))).udid, "PAD")
        XCTAssertThrowsError(try alloc.claimDevice(req("APP-3", workdir: wt("wt-c")))) { error in
            guard case AllocatorError.physicalDeviceBusy(let detail) = error else {
                return XCTFail("expected busy, got \(error)")
            }
            XCTAssertTrue(detail.contains("\"APP-1\""))
        }
    }

    func testNamedClaimOfLeasedDeviceIsBusy() throws {
        let alloc = makeAllocator()
        _ = try alloc.claimDevice(req("APP-1", workdir: wt("wt-a")))
        XCTAssertThrowsError(try alloc.claimDevice(req("APP-2", workdir: wt("wt-b"), device: "Jay's iPhone"))) {
            guard case AllocatorError.physicalDeviceBusy = $0 else { return XCTFail("\($0)") }
        }
    }

    func testNamedClaimMayTakeUnreachableDeviceByNameOrUDID() throws {
        let alloc = makeAllocator()
        let byName = try alloc.claimDevice(req("APP-1", workdir: wt("wt-a"), device: "Jay's iPhone 13"))
        XCTAssertEqual(byName.udid, "OLD")
        XCTAssertFalse(byName.reachable)
        XCTAssertEqual(try alloc.claimDevice(req("APP-2", workdir: wt("wt-b"), device: "pad")).udid, "PAD")
    }

    func testOpenClaimNeverTakesUnreachableDevice() throws {
        stubPhysical([("OLD", "Jay's iPhone 13", "iPhone", "disconnected")])
        XCTAssertThrowsError(try makeAllocator().claimDevice(req("APP-1", workdir: wt("wt-a")))) {
            guard case AllocatorError.noPhysicalDevice = $0 else { return XCTFail("\($0)") }
        }
    }

    func testUnknownNameIsNoDevice() throws {
        XCTAssertThrowsError(try makeAllocator().claimDevice(req("A", workdir: wt("wt-a"), device: "Nope"))) {
            guard case AllocatorError.noPhysicalDevice(let detail) = $0 else { return XCTFail("\($0)") }
            XCTAssertTrue(detail.contains("Jay's iPad"))
        }
    }

    func testHoldingOneDeviceAndAskingForAnotherFails() throws {
        let alloc = makeAllocator()
        _ = try alloc.claimDevice(req("APP-1", workdir: wt("wt-a")))
        XCTAssertThrowsError(try alloc.claimDevice(req("APP-1", workdir: wt("wt-a"), device: "Jay's iPad"))) {
            guard case AllocatorError.alreadyHoldsPhysicalDevice = $0 else { return XCTFail("\($0)") }
        }
    }

    func testSimulatorAndDeviceLeasesCoexistForOneWorkdir() throws {
        let json = #"{"devices": {"iOS-27-0": [{"udid": "AAA", "name": "iPhone 18 Pro", "state": "Shutdown", "isAvailable": true}]}}"#
        runner.setResponse("xcrun simctl list -j devices", ProcessResult(status: 0, stdout: json, stderr: ""))
        let alloc = makeAllocator()
        let workdir = wt("wt-a")
        _ = try alloc.claim(ClaimRequest(label: "APP-1", agent: "a", workdir: workdir))
        _ = try alloc.claimDevice(req("APP-1", workdir: workdir))
        XCTAssertNotNil(try alloc.release(workdir: workdir, udid: nil, label: nil))
        XCTAssertEqual(try loadRegistry().devices.keys.sorted(), ["PHONE"])
        XCTAssertEqual(try alloc.releaseDevice(workdir: workdir, udid: nil, label: nil)?.label, "APP-1")
        let registry = try loadRegistry()
        XCTAssertTrue(registry.devices.isEmpty)
        XCTAssertEqual(registry.schema, 1)
    }

    func testRenewDevice() throws {
        let alloc = makeAllocator()
        _ = try alloc.claimDevice(req("APP-1", workdir: wt("wt-a")))
        now = now.addingTimeInterval(3000)
        XCTAssertEqual(try alloc.renewDevice(workdir: wt("wt-a"), ttl: 600)?.expiresAt, now.addingTimeInterval(600))
        XCTAssertNil(try alloc.renewDevice(workdir: wt("wt-b"), ttl: 600))
    }

    func testGcReapsExpiredDeviceButNotAnUnpluggedOne() throws {
        let alloc = makeAllocator()
        _ = try alloc.claimDevice(req("APP-1", workdir: wt("wt-a")))
        stubPhysical([])
        now = now.addingTimeInterval(600)
        XCTAssertEqual(try alloc.gc(), [])
        now = now.addingTimeInterval(7200)
        XCTAssertEqual(try alloc.gc(), ["PHONE"])
        XCTAssertTrue(try loadRegistry().devices.isEmpty)
    }

    func testInventoryListsLeasedAndFreeDevices() throws {
        let alloc = makeAllocator()
        _ = try alloc.claimDevice(req("APP-1", workdir: wt("wt-a")))
        let inventory = try alloc.inventory()
        XCTAssertEqual(inventory.leasedPhysical.map(\.udid), ["PHONE"])
        XCTAssertEqual(inventory.leasedPhysical.first?.device?.reachable, true)
        XCTAssertEqual(inventory.freePhysical.map(\.udid), ["PAD", "OLD"])
    }

    func testDeviceLeaseSavesSchemaTwo() throws {
        _ = try makeAllocator().claimDevice(req("APP-1", workdir: wt("wt-a")))
        let text = try String(contentsOf: dir.appendingPathComponent("registry.json"))
        XCTAssertTrue(text.contains(#""schema" : 2"#))
    }
}
