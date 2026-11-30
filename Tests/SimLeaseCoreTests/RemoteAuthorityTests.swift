import XCTest
@testable import SimLeaseCore

/// Captures the argv and stdin a single forwarded call produces, and replies with a
/// canned authority response — so the client's build/parse logic is tested without ssh.
final class RecordingRunner: ProcessRunner, @unchecked Sendable {
    var result: ProcessResult
    var lastArgs: [String] = []
    var lastStdin: Data?

    init(_ result: ProcessResult) { self.result = result }

    func run(_ arguments: [String]) throws -> ProcessResult { try run(arguments, stdin: nil) }

    func run(_ arguments: [String], stdin: Data?) throws -> ProcessResult {
        lastArgs = arguments
        lastStdin = stdin
        return result
    }
}

final class RemoteAuthorityTests: XCTestCase {
    let config = Config(authorityHost: "mini")
    let phone = PhysicalDevice(udid: "PHONE", name: "Jay's iPhone", model: "iPhone 17 Pro",
                               family: "iPhone", osVersion: "27.2", reachable: true)

    func ok(_ json: String) -> RecordingRunner { RecordingRunner(ProcessResult(status: 0, stdout: json, stderr: "")) }

    func testShellQuoteEscapesApostrophes() {
        XCTAssertEqual(RemoteAuthority.shellQuote("Jay's iPhone"), "'Jay'\\''s iPhone'")
        XCTAssertEqual(RemoteAuthority.shellQuote("plain"), "'plain'")
    }

    func testClaimBuildsSshArgvAndShipsDevicesOverStdin() throws {
        let runner = ok(#"{"udid":"PHONE","device":"Jay's iPhone","model":"iPhone 17 Pro","reused":false,"reachable":true,"host":"m1"}"#)
        let remote = RemoteAuthority(config: config, me: "m1", runner: runner)
        let request = DeviceClaimRequest(label: "search", agent: "claude-code", workdir: "/m1/wt", ttl: 3600)

        let result = try remote.claimDevice(request, devices: [phone])
        XCTAssertEqual(result.udid, "PHONE")
        XCTAssertEqual(result.name, "Jay's iPhone")
        XCTAssertFalse(result.reused)

        // Transport: ssh to the authority, with a short connect timeout and batch mode.
        XCTAssertEqual(runner.lastArgs.first, "ssh")
        XCTAssertTrue(runner.lastArgs.contains("mini"))
        XCTAssertTrue(runner.lastArgs.contains("BatchMode=yes"))
        // The remote command carries the origin identity and reads devices from stdin.
        let remoteCommand = try XCTUnwrap(runner.lastArgs.last)
        for token in ["'claim'", "'--physical'", "'--json'", "'--origin-host' 'm1'",
                      "'--origin-workdir' '/m1/wt'", "'--label' 'search'", "'--ttl' '3600'", "'--devices-stdin'"] {
            XCTAssertTrue(remoteCommand.contains(token), "missing \(token) in: \(remoteCommand)")
        }
        // The candidate device list travels over stdin, not the command line.
        let shipped = try JSONDecoder().decode([PhysicalDevice].self, from: XCTUnwrap(runner.lastStdin))
        XCTAssertEqual(shipped, [phone])
    }

    func testNamedClaimPassesDeviceFlag() throws {
        let runner = ok(#"{"udid":"PHONE","device":"Jay's iPhone","model":"x","reused":false,"reachable":true}"#)
        let request = DeviceClaimRequest(label: "l", agent: "a", workdir: "/w", device: "Jay's iPhone", ttl: 60)
        _ = try RemoteAuthority(config: config, me: "m1", runner: runner).claimDevice(request, devices: [phone])
        XCTAssertTrue(try XCTUnwrap(runner.lastArgs.last).contains("'--device' 'Jay'\\''s iPhone'"))
    }

    func testBusyResponseThrowsRetryableBusy() {
        let runner = ok(#"{"error":"busy","detail":"Jay's iPhone is leased to \"track\" (m2:/m2/wt, 59m left)"}"#)
        let request = DeviceClaimRequest(label: "l", agent: "a", workdir: "/w", ttl: 60)
        XCTAssertThrowsError(try RemoteAuthority(config: config, me: "m1", runner: runner).claimDevice(request, devices: [phone])) {
            guard case AllocatorError.physicalDeviceBusy(let detail) = $0 else { return XCTFail("\($0)") }
            XCTAssertTrue(detail.contains("track"))
        }
    }

    func testOtherErrorThrowsFatalRefusal() {
        let runner = ok(#"{"error":"no_device","detail":"simlease: no physical device available"}"#)
        let request = DeviceClaimRequest(label: "l", agent: "a", workdir: "/w", ttl: 60)
        XCTAssertThrowsError(try RemoteAuthority(config: config, me: "m1", runner: runner).claimDevice(request, devices: [phone])) {
            guard case let error as RemoteRefused = $0 else { return XCTFail("\($0)") }
            XCTAssertTrue(error.detail.contains("no physical device"))
        }
    }

    func testUnreachableAuthorityFailsClosed() {
        // ssh couldn't connect: non-zero exit, nothing on stdout.
        let runner = RecordingRunner(ProcessResult(status: 255, stdout: "",
                                                   stderr: "ssh: connect to host mini port 22: Host is down"))
        let request = DeviceClaimRequest(label: "l", agent: "a", workdir: "/w", ttl: 60)
        XCTAssertThrowsError(try RemoteAuthority(config: config, me: "m1", runner: runner).claimDevice(request, devices: [phone])) {
            guard case let error as AuthorityUnreachable = $0 else { return XCTFail("\($0)") }
            XCTAssertEqual(error.host, "mini")
            XCTAssertTrue(error.detail.contains("Host is down"))
        }
    }

    func testGarbageStdoutIsTreatedAsUnreachable() {
        // Reached something, but not simlease-returning-JSON: refuse rather than guess.
        let runner = ok("not json")
        let request = DeviceClaimRequest(label: "l", agent: "a", workdir: "/w", ttl: 60)
        XCTAssertThrowsError(try RemoteAuthority(config: config, me: "m1", runner: runner).claimDevice(request, devices: [phone])) {
            guard case is AuthorityUnreachable = $0 else { return XCTFail("\($0)") }
        }
    }

    func testDeviceLeasesDecodesAuthorityStatus() throws {
        let json = #"""
        {"schema":2,"device_leases":{"PHONE":{"label":"search","agent":"claude-code","workdir":"/m1/wt",
         "original_name":"Jay's iPhone","renamed":false,"created":false,
         "claimed_at":"2026-10-23T20:00:00Z","expires_at":"2026-10-23T22:00:00Z","host":"m1"}}}
        """#
        let runner = ok(json)
        let leases = try RemoteAuthority(config: config, me: "m1", runner: runner).deviceLeases()
        XCTAssertEqual(leases["PHONE"]?.host, "m1")
        XCTAssertEqual(leases["PHONE"]?.label, "search")
        XCTAssertEqual(runner.lastArgs.last, "'simlease' 'status' '--json' '--leased'")
    }

    func testReleaseBuildsScopedArgv() throws {
        let runner = ok(#"{"released":true,"device":"Jay's iPhone","label":"search"}"#)
        let response = try RemoteAuthority(config: config, me: "m1", runner: runner)
            .releaseDevice(workdir: "/m1/wt", udid: nil, label: nil)
        XCTAssertTrue(response.released)
        let remoteCommand = try XCTUnwrap(runner.lastArgs.last)
        for token in ["'release'", "'--physical'", "'--origin-host' 'm1'", "'--origin-workdir' '/m1/wt'"] {
            XCTAssertTrue(remoteCommand.contains(token), "missing \(token) in: \(remoteCommand)")
        }
    }

    func testNothingToReleaseNamesThisMac() {
        XCTAssertEqual(Config().nothingToReleaseMessage(me: "jayson-mini", checkedAuthority: false),
                       "simlease: nothing to release on jayson-mini")
        // this Mac is the authority: nothing was forwarded, so no authority to name
        XCTAssertEqual(config.nothingToReleaseMessage(me: "mini", checkedAuthority: true),
                       "simlease: nothing to release on mini")
    }

    func testNothingToReleaseNamesTheAuthorityItAsked() {
        XCTAssertEqual(config.nothingToReleaseMessage(me: "m5", checkedAuthority: true),
                       "simlease: nothing to release on m5 (device leases checked on authority mini)")
        XCTAssertEqual(config.nothingToReleaseMessage(me: "m5", checkedAuthority: false),
                       "simlease: nothing to release on m5")
    }
}
