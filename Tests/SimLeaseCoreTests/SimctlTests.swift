import XCTest
@testable import SimLeaseCore

final class SimctlTests: XCTestCase {
    func testDevicesParsesFlattenedList() throws {
        let json = """
        {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-26-0": [
            {"udid": "AAA", "name": "iPhone 17 Pro", "state": "Booted", "isAvailable": true},
            {"udid": "BBB", "name": "iPhone 16 Pro", "state": "Shutdown", "isAvailable": true}
        ]}}
        """
        let runner = FakeRunner()
        runner.setResponse("xcrun simctl list -j devices",
                           ProcessResult(status: 0, stdout: json, stderr: ""))
        let devices = try Simctl(runner: runner).devices(availableOnly: false)
        XCTAssertEqual(devices.count, 2)
        XCTAssertEqual(devices.first(where: { $0.udid == "AAA" })?.state, "Booted")
    }

    func testCreateReturnsTrimmedUDID() throws {
        let runner = FakeRunner()
        runner.setResponse("xcrun simctl create",
                           ProcessResult(status: 0, stdout: "NEW-UDID\n", stderr: ""))
        let udid = try Simctl(runner: runner)
            .create(name: "X", deviceTypeID: "dt", runtimeID: "rt")
        XCTAssertEqual(udid, "NEW-UDID")
    }

    /// Modeled on `simctl list -j runtimes` from a Mac with Xcode 27.2 and the iPhone Duo
    /// runtime installed: two iOS 27.2 runtimes, the Duo listed only by its own.
    static let runtimesJSON = """
    {"runtimes": [
        {"identifier": "rt-26-0", "name": "iOS 26.0", "version": "26.0", "isAvailable": true,
         "supportedDeviceTypes": [{"identifier": "dt-17-pro", "name": "iPhone 17 Pro"}]},
        {"identifier": "rt-27-2", "name": "iOS 27.2", "version": "27.2", "isAvailable": true,
         "supportedDeviceTypes": [{"identifier": "dt-18-pro", "name": "iPhone 18 Pro"},
                                  {"identifier": "dt-17-pro", "name": "iPhone 17 Pro"}]},
        {"identifier": "rt-27-2-iPhone19-4", "name": "iOS 27.2", "version": "27.2", "isAvailable": true,
         "supportedDeviceTypes": [{"identifier": "dt-duo", "name": "iPhone Duo"}]},
        {"identifier": "rt-28-0-gone", "name": "iOS 28.0", "version": "28.0", "isAvailable": false,
         "supportedDeviceTypes": [{"identifier": "dt-duo", "name": "iPhone Duo"},
                                  {"identifier": "dt-18-pro", "name": "iPhone 18 Pro"}]},
        {"identifier": "rt-tv", "name": "tvOS 27.2", "version": "27.2", "isAvailable": true,
         "supportedDeviceTypes": [{"identifier": "dt-tv", "name": "Apple TV"}]}
    ]}
    """

    func simctl(runtimes json: String = SimctlTests.runtimesJSON) -> Simctl {
        let runner = FakeRunner()
        runner.setResponse("xcrun simctl list -j runtimes",
                           ProcessResult(status: 0, stdout: json, stderr: ""))
        return Simctl(runner: runner)
    }

    func testRuntimeForOrdinaryDeviceIsNewestGenericOne() throws {
        XCTAssertEqual(try simctl().runtime(for: "dt-18-pro"), "rt-27-2")
        XCTAssertEqual(try simctl().runtime(for: "dt-17-pro"), "rt-27-2")
    }

    func testRuntimeForDeviceWithItsOwnRuntimeIsThatRuntime() throws {
        XCTAssertEqual(try simctl().runtime(for: "dt-duo"), "rt-27-2-iPhone19-4")
    }

    func testRuntimeIsNilWhenNoAvailableIOSRuntimeSupportsTheDevice() throws {
        XCTAssertNil(try simctl().runtime(for: "dt-unknown"))
        XCTAssertNil(try simctl().runtime(for: "dt-tv"))
    }

    func testRuntimeTieGoesToTheOneExistingSimulatorsUse() throws {
        let json = """
        {"runtimes": [
            {"identifier": "rt-a", "name": "iOS 27.2", "version": "27.2", "isAvailable": true,
             "supportedDeviceTypes": [{"identifier": "dt-duo"}]},
            {"identifier": "rt-b", "name": "iOS 27.2", "version": "27.2", "isAvailable": true,
             "supportedDeviceTypes": [{"identifier": "dt-duo"}]},
            {"identifier": "rt-old", "name": "iOS 26.0", "version": "26.0", "isAvailable": true,
             "supportedDeviceTypes": [{"identifier": "dt-duo"}]}
        ]}
        """
        XCTAssertEqual(try simctl(runtimes: json).runtime(for: "dt-duo"), "rt-a")
        XCTAssertEqual(try simctl(runtimes: json).runtime(for: "dt-duo", inUse: ["rt-b", "rt-a", "rt-b"]), "rt-b")
        // Being in use never beats a newer version.
        XCTAssertEqual(try simctl(runtimes: json).runtime(for: "dt-duo", inUse: ["rt-old", "rt-old"]), "rt-a")
    }

    func testRuntimeWithoutSupportedDeviceTypesStillPicksHighestVersion() throws {
        let json = """
        {"runtimes": [
            {"identifier": "old", "name": "iOS 17.5", "version": "17.5", "isAvailable": true},
            {"identifier": "new", "name": "iOS 26.0", "version": "26.0", "isAvailable": true},
            {"identifier": "tv", "name": "tvOS 26.0", "version": "26.0", "isAvailable": true}
        ]}
        """
        XCTAssertEqual(try simctl(runtimes: json).runtime(for: "anything"), "new")
    }

    func testPreferredDeviceTypePicksFirstMatch() throws {
        let json = """
        {"devicetypes": [
            {"name": "iPhone 15 Pro", "identifier": "dt-15"},
            {"name": "iPhone 17 Pro", "identifier": "dt-17"}
        ]}
        """
        let runner = FakeRunner()
        runner.setResponse("xcrun simctl list -j devicetypes",
                           ProcessResult(status: 0, stdout: json, stderr: ""))
        let result = try Simctl(runner: runner)
            .preferredDeviceType(from: ["iPhone 17 Pro", "iPhone 16 Pro"])
        XCTAssertEqual(result?.id, "dt-17")
    }
}
