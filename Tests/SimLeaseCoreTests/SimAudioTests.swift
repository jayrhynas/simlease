import XCTest
@testable import SimLeaseCore

final class SimAudioTests: XCTestCase {
    let enumerate = """
        Port:
            UUID: 0E1F
            Class: Audio
            Guest Audio Input -> Default Host Audio Device
            Guest Audio Output -> Default Host Audio Device
            Host Audio Devices:
                10AC50A1-0000-0000-191E-0104A5371F78: DELL U2520D (0 In / 2 Out)
                BlackHole2ch_UID: BlackHole 2ch (2 In / 2 Out)
                BuiltInMicrophoneDevice: MacBook Pro Microphone (1 In / 0 Out)
                BuiltInSpeakerDevice: MacBook Pro Speakers (0 In / 2 Out)

        Port:
            UUID: F97D
            Class: Unknown
        """

    func testParsesOutputDevicesOnly() {
        XCTAssertEqual(SimAudio.parseHostOutputs(enumerate), [
            "10AC50A1-0000-0000-191E-0104A5371F78": "DELL U2520D",
            "BlackHole2ch_UID": "BlackHole 2ch",
            "BuiltInSpeakerDevice": "MacBook Pro Speakers",
        ])
    }

    func testMuteRoutesToBlackHole() {
        let runner = FakeRunner()
        runner.setResponse("xcrun simctl io SIM enumerate", ProcessResult(status: 0, stdout: enumerate, stderr: ""))
        let outcome = SimAudio(runner: runner).apply("SIM", audible: false, muteOutput: "BlackHole2ch_UID")
        XCTAssertEqual(outcome, .muted)
        XCTAssertEqual(runner.calls.last, ["xcrun", "devicectl", "device", "settings", "audio",
                                           "-d", "SIM", "--output-device", "BlackHole2ch_UID", "-q"])
    }

    /// devicectl accepts an unknown UID and pins the simulator to the speakers, so a
    /// missing mute device must never reach it.
    func testMissingMuteDeviceLeavesRouteAlone() {
        let runner = FakeRunner()
        runner.setResponse("xcrun simctl io SIM enumerate", ProcessResult(status: 0, stdout: enumerate, stderr: ""))
        let outcome = SimAudio(runner: runner).apply("SIM", audible: false, muteOutput: "Loopback_UID")
        XCTAssertEqual(outcome, .muteDeviceMissing("Loopback_UID"))
        XCTAssertFalse(runner.calls.contains { $0.contains("devicectl") })
    }

    func testAudibleFollowsSystemDefault() {
        let runner = FakeRunner()
        XCTAssertEqual(SimAudio(runner: runner).apply("SIM", audible: true, muteOutput: "BlackHole2ch_UID"), .audible)
        XCTAssertEqual(runner.calls, [["xcrun", "devicectl", "device", "settings", "audio",
                                       "-d", "SIM", "--output-device", "systemDefault", "-q"]])
    }

    func testMutingDisabledTouchesNothing() {
        let runner = FakeRunner()
        XCTAssertEqual(SimAudio(runner: runner).apply("SIM", audible: false, muteOutput: nil), .audible)
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testDevicectlFailureIsReported() {
        let runner = FakeRunner()
        runner.setResponse("xcrun simctl io SIM enumerate", ProcessResult(status: 0, stdout: enumerate, stderr: ""))
        runner.setResponse("xcrun devicectl", ProcessResult(status: 1, stdout: "", stderr: "device is shut down"))
        XCTAssertEqual(SimAudio(runner: runner).apply("SIM", audible: false, muteOutput: "BlackHole2ch_UID"),
                       .failed("device is shut down"))
    }

    func testCurrentRoute() {
        let runner = FakeRunner()
        runner.setResponse("xcrun simctl io SIM enumerate", ProcessResult(status: 0, stdout: enumerate, stderr: ""))
        XCTAssertEqual(SimAudio(runner: runner).currentRoute("SIM"), "Default Host Audio Device")
    }

    func testMuteOutputEnvironment() {
        XCTAssertEqual(SimAudio.muteOutput(environment: [:]), "BlackHole2ch_UID")
        XCTAssertEqual(SimAudio.muteOutput(environment: ["SIMLEASE_MUTE_OUTPUT": "X_UID"]), "X_UID")
        XCTAssertNil(SimAudio.muteOutput(environment: ["SIMLEASE_MUTE_OUTPUT": ""]))
    }
}
