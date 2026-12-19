import Foundation
import Testing
@testable import SusurroCore

private final class StubTarget: LatchTarget {
    let pin: LatchPin
    init(_ request: LatchPinRequest) {
        pin = LatchPin(method: BridgeID(rawValue: "stub"), bundleID: request.bundleID, appName: request.appName,
                       documentName: "doc", handle: String(request.token))
    }
    func context() -> LatchBridgeReply { .value("") }
    func insert(_ text: String) -> LatchBridgeReply { .value(text) }
    func release() {}
}

private struct StubBridge: LatchingBridge, ContextReadingBridge {
    var id = BridgeID(rawValue: "stub")
    var bundleIDs: Set<String> = ["com.example.Stub"]
    var name = "stub"
    var documentNoun = "page"
    var failure: BridgeError?
    var pill: String?
    func textBeforeCursor() -> String? { "ctx" }
    func pin(_ request: LatchPinRequest) throws(BridgeError) -> any LatchTarget {
        if let failure { throw failure }
        return StubTarget(request)
    }
    func refusalPill(for error: BridgeError) -> String? { pill }
}

@Suite struct BridgeRegistryTests {
    let request = LatchPinRequest(pid: 42, bundleID: "com.example.Stub", appName: "Stub", token: 7)
    let allow = LatchAllowlist(entries: [LatchCapability(bundleID: "com.example.Stub", method: BridgeID(rawValue: "stub"))])

    @Test func standardRegistryWiring() {
        let r = BridgeRegistry.standard
        #expect(r.contextReader(for: "org.gnu.Emacs")?.name == "emacs")
        #expect(r.contextReader(for: "md.obsidian") == nil)          // Obsidian context stays on AX
        #expect(r.contextReader(for: "com.apple.Safari") == nil)
        #expect(r.contextReader(for: nil) == nil)
        #expect(r.latchBridge(.emacsServer)?.documentNoun == "buffer")
        #expect(r.latchBridge(.obsidianCLI)?.documentNoun == "note")
        #expect(r.latchBridge(.axSelectedText)?.documentNoun == "document")
    }

    /// Why latching was refused, and the pill shown: a bridge's own pill when
    /// it has one, otherwise the generic "not supported" pill.
    struct Refusal: Sendable, CustomTestStringConvertible {
        var name: String
        var allowlisted = true
        var compiledIn = true
        var failure: BridgeError?
        var bridgePill: String?
        var refusal: LatchRefusal
        var pill = "Latching isn't supported in Stub"
        var testDescription: String { name }
    }

    @Test(arguments: [
        Refusal(name: "not allowlisted", allowlisted: false, refusal: .notAllowlisted),
        Refusal(name: "allowlisted but not compiled in", compiledIn: false,
                refusal: .bridgeMissing(BridgeID(rawValue: "stub"))),
        Refusal(name: "bridge failure with its own pill", failure: .notEnabled, bridgePill: "Turn it on",
                refusal: .bridgeFailed(.notEnabled, pill: "Turn it on"), pill: "Turn it on"),
        Refusal(name: "bridge failure without a pill", failure: .noTarget,
                refusal: .bridgeFailed(.noTarget, pill: nil)),
    ])
    func refusal(_ c: Refusal) {
        var b = StubBridge(); b.failure = c.failure; b.pill = c.bridgePill
        let r = LatchPolicy.engage(request, allowlist: c.allowlisted ? allow : LatchAllowlist(entries: []),
                                   registry: BridgeRegistry(c.compiledIn ? [b] : []))
        guard case .failure(let refusal) = r else { Issue.record("engaged"); return }
        #expect(refusal == c.refusal)
        #expect(refusal.pill(appName: "Stub") == c.pill)
    }

    @Test func engagesAndPassesTheRequest() {
        guard case .success(let t) = LatchPolicy.engage(request, allowlist: allow, registry: BridgeRegistry([StubBridge()])) else {
            Issue.record("refused"); return
        }
        #expect(t.pin.handle == "7" && t.pin.appName == "Stub")
    }

    @Test func obsidianPillsUnchanged() {
        let o = ObsidianBridge()
        #expect(o.refusalPill(for: .notEnabled) == "Latching in Obsidian needs Settings → General → Command line interface")
        #expect(o.refusalPill(for: .unsupportedVersion(found: [1, 13], minimum: [1, 14, 5])) == "Latching needs Obsidian 1.14.5 or later")
        #expect(o.refusalPill(for: .noTarget) == nil)
    }

    @Test func noCentralSwitchLeft() throws {
        // The app target must not know individual bridges (docs/BRIDGES.md §5).
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let appDir = root.appendingPathComponent("Sources/Susurro")
        let files = try FileManager.default.contentsOfDirectory(atPath: appDir.path).filter { $0.hasSuffix(".swift") }
        for file in files {
            let text = try String(contentsOf: appDir.appendingPathComponent(file), encoding: .utf8)
            for banned in ["EmacsBridge", "ObsidianBridge", "AXSelectedTextBridge", ".emacsServer", ".obsidianCLI", "ObsidianLatchJS", "EmacsLatchLisp"] {
                #expect(!text.contains(banned), "\(file) mentions \(banned)")
            }
        }
    }
}
