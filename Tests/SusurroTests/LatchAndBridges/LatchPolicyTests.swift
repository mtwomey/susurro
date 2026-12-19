import Foundation
import Testing
@testable import SusurroCore

/// Live latch policy: capability version gate and LatchPolicy.engage refusals.
@Suite struct LatchPolicyTests {
    @Test func bundledEntriesDecodeWithoutMinAppVersion() throws {
        let json = Data(#"{"bundleID":"x","method":"emacsServer"}"#.utf8)
        let c = try JSONDecoder().decode(LatchCapability.self, from: json)
        #expect(c.minAppVersion == nil)
        #expect(c.admits(appVersion: nil))
    }

    @Test func minAppVersionGatesEngageFullSupportOrNothing() {
        let c = LatchCapability(bundleID: "x", method: .axSelectedText, minAppVersion: [1, 19])
        #expect(c.admits(appVersion: [1, 19]))
        #expect(c.admits(appVersion: [1, 19, 1]))
        #expect(c.admits(appVersion: [2]))
        #expect(!c.admits(appVersion: [1, 18, 9]))
        #expect(!c.admits(appVersion: nil))
        #expect(LatchAllowlist.parseVersion("1.14.5") == [1, 14, 5])
        #expect(LatchAllowlist.parseVersion("1.2b") == nil)
        #expect(LatchAllowlist.parseVersion(nil) == nil)
    }

    @Test func engageRefusesTooOldAppBeforeTouchingTheBridge() {
        let list = LatchAllowlist(entries: [LatchCapability(bundleID: "x", method: .emacsServer, minAppVersion: [30])])
        let request = LatchPinRequest(pid: 1, bundleID: "x", appName: "Emacs", token: 1, appVersion: [29, 4])
        let result = LatchPolicy.engage(request, allowlist: list, registry: BridgeRegistry([]))
        guard case .failure(let refusal) = result else { Issue.record("engaged"); return }
        #expect(refusal == .appVersionTooOld(minimum: [30]))
        #expect(refusal.pill(appName: "Emacs") == "Latching needs Emacs 30 or later")
        // Version OK: the policy moves on to the registry (empty here).
        let ok = LatchPinRequest(pid: 1, bundleID: "x", appName: "Emacs", token: 1, appVersion: [30, 1])
        guard case .failure(let r2) = LatchPolicy.engage(ok, allowlist: list, registry: BridgeRegistry([])) else { return }
        #expect(r2 == .bridgeMissing(.emacsServer))
    }
}
