import Foundation
import Testing
@testable import LogicProMCP

@Suite("Live effects are refused in the test process")
struct LiveEffectGuardTests {
    @Test("this process is recognised as a test process and refuses live effects")
    func testProcessRefuses() {
        #expect(LiveEffectGuard.isTestProcess)
        if ProcessInfo.processInfo.environment["LOGIC_PRO_MCP_RUN_LIVE_QA"] != "1" {
            #expect(LiveEffectGuard.blocksLiveEffects)
            #expect(!LiveEffectGuard.allow("unit test probe"))
        }
    }

    @Test("a live lane opts in, a child inherits the refusal, a server allows by default")
    func environmentRules() {
        #expect(LiveEffectGuard.blocks(environment: [:], isTestProcess: true))
        #expect(!LiveEffectGuard.blocks(environment: ["LOGIC_PRO_MCP_RUN_LIVE_QA": "1"], isTestProcess: true))
        #expect(LiveEffectGuard.blocks(environment: ["LOGIC_PRO_MCP_RUN_LIVE_QA": "0"], isTestProcess: true))
        #expect(!LiveEffectGuard.blocks(
            environment: ["LOGIC_MCP_NATIVE_MIXER_RECOVERY_PROJECT": "/p.logicx"], isTestProcess: true))
        #expect(LiveEffectGuard.blocks(environment: [LiveEffectGuard.environmentKey: "1"], isTestProcess: false))
        #expect(!LiveEffectGuard.blocks(environment: [:], isTestProcess: false))
    }

    @Test("a spawned server is told to refuse live effects")
    func childEnvironmentCarriesTheRefusal() {
        guard LiveEffectGuard.blocksLiveEffects else { return }
        #expect(LiveEffectGuard.childEnvironment(["A": "1"])[LiveEffectGuard.environmentKey] == "1")
    }

    @Test("osascript is refused before it is spawned")
    func osascriptIsRefused() {
        guard LiveEffectGuard.blocksLiveEffects else { return }
        let result = BoundedProcessRunner.run(
            executable: "/usr/bin/osascript", arguments: ["-e", "return 1"], timeout: 5)
        guard case .spawnFailed = result else {
            Issue.record("expected spawnFailed, got \(result)")
            return
        }
    }
}
