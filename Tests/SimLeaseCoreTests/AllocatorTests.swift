import XCTest
@testable import SimLeaseCore

final class AllocatorTests: XCTestCase {
    var dir: URL!
    var runner: FakeRunner!
    var now: Date!

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        runner = FakeRunner()
        now = Date(timeIntervalSince1970: 2_000_000)
        stubDevices([("AAA", "iPhone 17 Pro", "Shutdown"), ("BBB", "iPhone 16 Pro", "Shutdown")])
    }

    func stubDevices(_ devs: [(String, String, String)]) {
        let items = devs.map {
            #"{"udid": "\#($0.0)", "name": "\#($0.1)", "state": "\#($0.2)", "isAvailable": true}"#
        }.joined(separator: ",")
        let json = #"{"devices": {"iOS-26-0": [\#(items)]}}"#
        runner.setResponse("xcrun simctl list -j devices available",
                           ProcessResult(status: 0, stdout: json, stderr: ""))
        runner.setResponse("xcrun simctl list -j devices",
                           ProcessResult(status: 0, stdout: json, stderr: ""))
    }

    func makeAllocator() -> Allocator {
        Allocator(
            simctl: Simctl(runner: runner),
            paths: SimLeasePaths(
                registry: dir.appendingPathComponent("registry.json"),
                lock: dir.appendingPathComponent("lock")),
            localHost: "mini",
            now: { self.now })
    }

    func wt(_ name: String) -> String {
        let path = dir.appendingPathComponent(name).path
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func req(_ label: String, workdir: String? = nil) -> ClaimRequest {
        ClaimRequest(label: label, agent: "claude-code", workdir: workdir ?? wt("wt-a"),
                     deviceName: nil, ttl: 7200, rename: true)
    }

    func loadRegistry() throws -> Registry {
        try RegistryStore.load(at: dir.appendingPathComponent("registry.json"))
    }

    func testClaimPrefersIPhone17Pro() throws {
        let result = try makeAllocator().claim(req("APP-1"))
        XCTAssertEqual(result.udid, "AAA")
        XCTAssertFalse(result.created)
        XCTAssertTrue(runner.calls.contains(["xcrun", "simctl", "rename", "AAA", "🔒 APP-1 · iPhone 17 Pro"]))
    }

    func testNewLeaseStartsMutedAndAudibleSticksToReclaims() throws {
        let allocator = makeAllocator()
        let first = try allocator.claim(req("audio"))
        XCTAssertFalse(first.audible)
        var loud = req("audio")
        loud.audible = true
        XCTAssertTrue(try allocator.claim(loud).audible)
        // A plain re-claim keeps the lease audible.
        XCTAssertTrue(try allocator.claim(req("audio")).audible)
        XCTAssertEqual(try loadRegistry().leases[first.udid]?.audible, true)
        try allocator.setAudible(false, udid: first.udid)
        XCTAssertFalse(try allocator.claim(req("audio")).audible)
    }

    func testReleasedSimulatorStartsMutedForTheNextLease() throws {
        let allocator = makeAllocator()
        var loud = req("audio")
        loud.audible = true
        let first = try allocator.claim(loud)
        _ = try allocator.release(workdir: wt("wt-a"), udid: nil, label: nil)
        let next = try allocator.claim(req("other", workdir: wt("wt-b")))
        XCTAssertEqual(next.udid, first.udid)
        XCTAssertFalse(next.audible)
    }

    func testSetAudibleWithoutLeaseReturnsNil() throws {
        XCTAssertNil(try makeAllocator().setAudible(true, udid: "NOPE"))
    }

    func testStickyReclaimSameWorkdirReusesAndRenews() throws {
        let alloc = makeAllocator()
        _ = try alloc.claim(req("APP-1"))
        now = now.addingTimeInterval(3600)
        let second = try alloc.claim(req("APP-1"))
        XCTAssertEqual(second.udid, "AAA")
        XCTAssertTrue(second.reused)
        let lease = try loadRegistry().leases["AAA"]
        XCTAssertEqual(lease?.expiresAt, now.addingTimeInterval(7200))
    }

    func testSecondWorkdirGetsDifferentDevice() throws {
        let alloc = makeAllocator()
        _ = try alloc.claim(req("APP-1", workdir: wt("wt-a")))
        let second = try alloc.claim(req("APP-2", workdir: wt("wt-b")))
        XCTAssertEqual(second.udid, "BBB")
    }

    func testExpiredLeaseIsReclaimableAndNameRestored() throws {
        let alloc = makeAllocator()
        _ = try alloc.claim(req("APP-1", workdir: wt("wt-a")))
        now = now.addingTimeInterval(8000)
        let second = try alloc.claim(req("APP-2", workdir: wt("wt-b")))
        XCTAssertEqual(second.udid, "AAA")
        XCTAssertTrue(runner.calls.contains(["xcrun", "simctl", "rename", "AAA", "iPhone 17 Pro"]))
    }

    func testAllTakenCreatesCloneOnLatestRuntime() throws {
        runner.setResponse("xcrun simctl list -j devicetypes", ProcessResult(status: 0, stdout:
            #"{"devicetypes": [{"name": "iPhone 17 Pro", "identifier": "dt-17"}]}"#, stderr: ""))
        runner.setResponse("xcrun simctl list -j runtimes", ProcessResult(status: 0, stdout:
            #"{"runtimes": [{"identifier": "rt-26", "name": "iOS 26.0", "version": "26.0", "isAvailable": true}]}"#, stderr: ""))
        runner.setResponse("xcrun simctl create", ProcessResult(status: 0, stdout: "NEW\n", stderr: ""))
        let alloc = makeAllocator()
        _ = try alloc.claim(req("APP-1", workdir: wt("wt-a")))
        _ = try alloc.claim(req("APP-2", workdir: wt("wt-b")))
        let third = try alloc.claim(req("APP-3", workdir: wt("wt-c")))
        XCTAssertEqual(third.udid, "NEW")
        XCTAssertTrue(third.created)
        XCTAssertTrue(runner.calls.contains {
            Array($0.prefix(4)) == ["xcrun", "simctl", "create", "🔒 APP-3 · iPhone 17 Pro"]
        })
    }

    /// Two iPhone Duos (one a hand-made "(2)") on the Duo's own runtime, plus an iPhone 17 Pro.
    func stubDuos(_ duos: [(String, String)]) {
        let items = duos.map {
            #"{"udid": "\#($0.0)", "name": "\#($0.1)", "state": "Shutdown", "isAvailable": true, "deviceTypeIdentifier": "dt-duo"}"#
        }.joined(separator: ",")
        let json = #"""
        {"devices": {
          "rt-27-2": [{"udid": "AAA", "name": "iPhone 17 Pro", "state": "Shutdown", "isAvailable": true, "deviceTypeIdentifier": "dt-17-pro"}],
          "rt-27-2-iPhone19-4": [\#(items)]}}
        """#
        runner.setResponse("xcrun simctl list -j devices available",
                           ProcessResult(status: 0, stdout: json, stderr: ""))
        runner.setResponse("xcrun simctl list -j devices",
                           ProcessResult(status: 0, stdout: json, stderr: ""))
        runner.setResponse("xcrun simctl list -j devicetypes", ProcessResult(status: 0, stdout: #"""
            {"devicetypes": [{"name": "iPhone 17 Pro", "identifier": "dt-17-pro"},
                             {"name": "iPhone Duo", "identifier": "dt-duo"}]}
            """#, stderr: ""))
        runner.setResponse("xcrun simctl list -j runtimes",
                           ProcessResult(status: 0, stdout: SimctlTests.runtimesJSON, stderr: ""))
        runner.setResponse("xcrun simctl create", ProcessResult(status: 0, stdout: "NEW\n", stderr: ""))
    }

    func named(_ label: String, _ device: String, workdir: String) -> ClaimRequest {
        ClaimRequest(label: label, agent: "claude-code", workdir: wt(workdir), deviceName: device)
    }

    func createCall() -> [String]? {
        runner.calls.first { Array($0.prefix(3)) == ["xcrun", "simctl", "create"] }
    }

    func testAllDuosTakenCreatesOneOnTheDuoRuntime() throws {
        stubDuos([("DUO1", "iPhone Duo")])
        let alloc = makeAllocator()
        XCTAssertEqual(try alloc.claim(named("A", "iPhone Duo", workdir: "wt-a")).udid, "DUO1")
        let second = try alloc.claim(named("B", "iPhone Duo", workdir: "wt-b"))
        XCTAssertTrue(second.created)
        XCTAssertEqual(second.deviceName, "iPhone Duo")
        XCTAssertEqual(createCall(),
                       ["xcrun", "simctl", "create", "🔒 B · iPhone Duo", "dt-duo", "rt-27-2-iPhone19-4"])
    }

    func testOrdinaryDeviceStillCreatedOnTheGenericRuntime() throws {
        stubDuos([("DUO1", "iPhone Duo")])
        let alloc = makeAllocator()
        _ = try alloc.claim(named("A", "iPhone 17 Pro", workdir: "wt-a"))
        _ = try alloc.claim(named("B", "iPhone 17 Pro", workdir: "wt-b"))
        XCTAssertEqual(createCall(),
                       ["xcrun", "simctl", "create", "🔒 B · iPhone 17 Pro", "dt-17-pro", "rt-27-2"])
    }

    func testNamedClaimTakesAFreeHandMadeClone() throws {
        stubDuos([("DUO1", "iPhone Duo"), ("DUO2", "iPhone Duo (2)")])
        let alloc = makeAllocator()
        XCTAssertEqual(try alloc.claim(named("A", "iPhone Duo", workdir: "wt-a")).udid, "DUO1")
        let second = try alloc.claim(named("B", "iPhone Duo", workdir: "wt-b"))
        XCTAssertEqual(second.udid, "DUO2")
        XCTAssertEqual(second.deviceName, "iPhone Duo (2)")
        XCTAssertFalse(second.created)
        XCTAssertNil(createCall())
    }

    func testExactNameBeatsAClone() throws {
        stubDuos([("DUO1", "iPhone Duo (2)"), ("DUO2", "iPhone Duo")])
        XCTAssertEqual(try makeAllocator().claim(named("A", "iPhone Duo", workdir: "wt-a")).udid, "DUO2")
    }

    func testCloneNameClaimTakesOnlyThatClone() throws {
        stubDuos([("DUO1", "iPhone Duo"), ("DUO2", "iPhone Duo (2)")])
        XCTAssertEqual(try makeAllocator().claim(named("A", "iPhone Duo (2)", workdir: "wt-a")).udid, "DUO2")
    }

    func testBusyCloneNameCreatesAnotherOfItsDeviceType() throws {
        stubDuos([("DUO1", "iPhone Duo"), ("DUO2", "iPhone Duo (2)")])
        let alloc = makeAllocator()
        _ = try alloc.claim(named("A", "iPhone Duo (2)", workdir: "wt-a"))
        let second = try alloc.claim(named("B", "iPhone Duo (2)", workdir: "wt-b"))
        XCTAssertTrue(second.created)
        XCTAssertEqual(second.deviceName, "iPhone Duo")
        XCTAssertEqual(createCall(),
                       ["xcrun", "simctl", "create", "🔒 B · iPhone Duo", "dt-duo", "rt-27-2-iPhone19-4"])
    }

    func testNoRuntimeForTheDeviceTypeIsNoDeviceAvailable() throws {
        stubDuos([("DUO1", "iPhone Duo")])
        runner.setResponse("xcrun simctl list -j runtimes", ProcessResult(status: 0, stdout: #"""
            {"runtimes": [{"identifier": "rt-27-2", "name": "iOS 27.2", "version": "27.2", "isAvailable": true,
                           "supportedDeviceTypes": [{"identifier": "dt-17-pro"}]}]}
            """#, stderr: ""))
        let alloc = makeAllocator()
        _ = try alloc.claim(named("A", "iPhone Duo", workdir: "wt-a"))
        XCTAssertThrowsError(try alloc.claim(named("B", "iPhone Duo", workdir: "wt-b"))) { error in
            XCTAssertTrue("\(error)".contains("no available iOS runtime supports iPhone Duo"), "\(error)")
        }
        XCTAssertNil(createCall())
    }

    func testCloneBase() {
        XCTAssertEqual(Allocator.cloneBase("iPhone Duo (2)"), "iPhone Duo")
        XCTAssertEqual(Allocator.cloneBase("iPhone Duo (12)"), "iPhone Duo")
        XCTAssertNil(Allocator.cloneBase("iPhone Duo"))
        XCTAssertNil(Allocator.cloneBase("iPhone SE (3rd generation)"))
        XCTAssertNil(Allocator.cloneBase("iPhone Duo ()"))
    }

    func testReleaseRestoresNameAndDeletesOnlyCreatedSims() throws {
        let alloc = makeAllocator()
        _ = try alloc.claim(req("APP-1"))
        let released = try alloc.release(workdir: wt("wt-a"), udid: nil, label: nil)
        XCTAssertEqual(released?.originalName, "iPhone 17 Pro")
        XCTAssertTrue(runner.calls.contains(["xcrun", "simctl", "rename", "AAA", "iPhone 17 Pro"]))
        XCTAssertFalse(runner.calls.contains(["xcrun", "simctl", "delete", "AAA"]))
        XCTAssertTrue(try loadRegistry().leases.isEmpty)
    }

    func testRenewExtendsLease() throws {
        let alloc = makeAllocator()
        _ = try alloc.claim(req("APP-1"))
        now = now.addingTimeInterval(3600)
        let renewed = try alloc.renew(workdir: wt("wt-a"), ttl: 7200)
        XCTAssertEqual(renewed?.expiresAt, now.addingTimeInterval(7200))
        XCTAssertNil(try alloc.renew(workdir: "/tmp/none", ttl: 7200))
    }

    func testGcReapsDeadWorkdirsAfterGrace() throws {
        let workdir = dir.appendingPathComponent("gone")
        try FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)
        let alloc = makeAllocator()
        _ = try alloc.claim(req("APP-1", workdir: workdir.path))
        XCTAssertEqual(try alloc.gc(), [])
        try FileManager.default.removeItem(at: workdir)
        XCTAssertEqual(try alloc.gc(), [])
        now = now.addingTimeInterval(120)
        XCTAssertEqual(try alloc.gc(), ["AAA"])
        XCTAssertTrue(runner.calls.contains(["xcrun", "simctl", "rename", "AAA", "iPhone 17 Pro"]))
    }

    func testGcWithNothingToReapDoesNotWriteRegistry() throws {
        XCTAssertEqual(try makeAllocator().gc(), [])
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("registry.json").path))
    }

    func testStatusListsLeasesWithDeviceState() throws {
        stubDevices([("AAA", "iPhone 17 Pro", "Booted"), ("BBB", "iPhone 16 Pro", "Shutdown")])
        let alloc = makeAllocator()
        _ = try alloc.claim(req("APP-1"))
        let rows = try alloc.status()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].udid, "AAA")
        XCTAssertEqual(rows[0].state, "Booted")
        XCTAssertEqual(rows[0].lease.label, "APP-1")
    }

    func testInventoryListsFreeDevicesInClaimOrder() throws {
        stubDevices([("AAA", "iPhone 17 Pro", "Shutdown"), ("BBB", "iPad Pro 11-inch", "Shutdown"),
                     ("CCC", "iPhone 16 Pro", "Booted"), ("DDD", "iPhone 14", "Shutdown")])
        let inventory = try makeAllocator().inventory()
        XCTAssertTrue(inventory.leased.isEmpty)
        XCTAssertEqual(inventory.free.map(\.name),
                       ["iPhone 17 Pro", "iPhone 16 Pro", "iPhone 14", "iPad Pro 11-inch"])
        XCTAssertEqual(inventory.free.first(where: { $0.udid == "CCC" })?.state, "Booted")
    }

    func testInventoryDropsLeasedDevicesFromTheFreePool() throws {
        let alloc = makeAllocator()
        _ = try alloc.claim(req("APP-1"))
        let inventory = try alloc.inventory()
        XCTAssertEqual(inventory.leased.map(\.udid), ["AAA"])
        XCTAssertEqual(inventory.free.map(\.udid), ["BBB"])
    }

    func testInventorySkipsUnavailableDevices() throws {
        let json = #"""
        {"devices": {"iOS-26-0": [
          {"udid": "AAA", "name": "iPhone 17 Pro", "state": "Shutdown", "isAvailable": true},
          {"udid": "ZZZ", "name": "iPhone 16 Pro", "state": "Shutdown", "isAvailable": false}]}}
        """#
        runner.setResponse("xcrun simctl list -j devices",
                           ProcessResult(status: 0, stdout: json, stderr: ""))
        XCTAssertEqual(try makeAllocator().inventory().free.map(\.udid), ["AAA"])
    }

    func testParallelClaimsGetDistinctUDIDs() throws {
        stubDevices([("AAA", "iPhone 17 Pro", "Shutdown"), ("BBB", "iPhone 16 Pro", "Shutdown"),
                     ("CCC", "iPhone 15 Pro", "Shutdown"), ("DDD", "iPhone 14", "Shutdown")])
        let results = UnsafeMutablePointer<[String]>.allocate(capacity: 1)
        results.initialize(to: [])
        let queue = DispatchQueue(label: "results")
        DispatchQueue.concurrentPerform(iterations: 4) { i in
            if let r = try? self.makeAllocator().claim(self.req("T\(i)", workdir: self.wt("wt-\(i)"))) {
                queue.sync { results.pointee.append(r.udid) }
            }
        }
        XCTAssertEqual(Set(results.pointee).count, 4)
        results.deinitialize(count: 1)
        results.deallocate()
    }
}
