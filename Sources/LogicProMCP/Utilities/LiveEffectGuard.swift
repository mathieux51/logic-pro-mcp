import CoreGraphics
import Foundation

/// Keeps the unit-test process from reaching the real Logic Pro.
///
/// Measured 2026-12-14: a full `swift test` run with Logic open created a summing stack in the
/// user's project. Tests that reach a `.production` runtime post real keys, run real AppleScript,
/// press real AX controls and send real MIDI to the ports Logic listens on. Inside a test process
/// those primitives refuse unless a live lane opts in; a server the tests spawn inherits the refusal
/// through `environmentKey`.
enum LiveEffectGuard {
    /// Set on a child process to make it refuse live effects too.
    static let environmentKey = "LOGIC_PRO_MCP_NO_LIVE_EFFECTS"
    /// The live lanes that are meant to drive Logic.
    static let liveOptInKeys = ["LOGIC_PRO_MCP_RUN_LIVE_QA", "LOGIC_MCP_NATIVE_MIXER_RECOVERY_PROJECT"]

    static let isTestProcess: Bool = {
        if NSClassFromString("XCTestCase") != nil { return true }
        if Bundle.allBundles.contains(where: { $0.bundleURL.pathExtension == "xctest" }) { return true }
        return CommandLine.arguments.contains { $0.contains(".xctest") }
    }()

    /// Whether live effects are refused in this process.
    static var blocksLiveEffects: Bool {
        blocks(environment: ProcessInfo.processInfo.environment, isTestProcess: isTestProcess)
    }

    static func blocks(environment: [String: String], isTestProcess: Bool) -> Bool {
        let optedIn = liveOptInKeys.contains { key in
            guard let value = environment[key] else { return false }
            return key == "LOGIC_PRO_MCP_RUN_LIVE_QA" ? value == "1" : !value.isEmpty
        }
        if optedIn { return false }
        return isTestProcess || environment[environmentKey] == "1"
    }

    /// True when the effect may run. A refusal is written to stderr so the test that reached a
    /// production runtime can be found.
    static func allow(_ effect: String) -> Bool {
        guard blocksLiveEffects else { return true }
        FileHandle.standardError.write(Data("[LiveEffectGuard] blocked \(effect)\n".utf8))
        return false
    }

    /// The environment for a child server: refuses live effects whenever this process does.
    static func childEnvironment(_ environment: [String: String]) -> [String: String] {
        guard blocksLiveEffects else { return environment }
        var out = environment
        out[environmentKey] = "1"
        return out
    }
}


extension CGEvent {
    /// `post(tap: .cghidEventTap)` unless live effects are refused in this process.
    func postToHIDIfLive() {
        guard LiveEffectGuard.allow("CGEvent HID post") else { return }
        post(tap: .cghidEventTap)
    }

    /// `postToPid(_:)` unless live effects are refused in this process.
    func postToPidIfLive(_ pid: pid_t) {
        guard LiveEffectGuard.allow("CGEvent postToPid") else { return }
        postToPid(pid)
    }
}
