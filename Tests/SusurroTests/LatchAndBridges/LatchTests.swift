import Foundation
import Testing
@testable import SusurroCore

@Suite struct LatchAllowlistTests {
    @Test func bundledV1Allowlist() {
        let list = LatchAllowlist.bundled
        #expect(list.method(for: "md.obsidian") == .obsidianCLI)
        #expect(list.method(for: "org.gnu.Emacs") == .emacsServer)
        // TextEdit only after its undo check passes; Notes off; others off.
        #expect(list.method(for: "com.apple.TextEdit") == nil)
        #expect(list.method(for: "com.apple.Notes") == nil)
        #expect(list.method(for: "com.apple.Safari") == nil)
        #expect(list.method(for: nil) == nil)
    }
}

@Suite struct LatchDeliveryTests {
    let pin = LatchPin(method: .obsidianCLI, bundleID: "md.obsidian", appName: "Obsidian",
                       documentName: "Scratch", handle: "leaf-1|Scratch.md", documentNoun: "note")

    @Test(arguments: [
        (" world.", LatchReadBack(contextBefore: "Hello", inserted: " world."), true, .delivered),
        (" world.", LatchReadBack(contextBefore: "", inserted: " wor"), true, .failed(.readBackMismatch)),
        ("x", nil, false, .failed(.targetGone)),
        ("x", nil, true, .failed(.bridgeUnavailable)),
    ] as [(sent: String, readBack: LatchReadBack?, targetAlive: Bool, outcome: LatchDelivery.Outcome)])
    func verify(_ c: (sent: String, readBack: LatchReadBack?, targetAlive: Bool, outcome: LatchDelivery.Outcome)) {
        #expect(LatchDelivery.verify(sent: c.sent, readBack: c.readBack, targetAlive: c.targetAlive) == c.outcome)
    }

    /// The pill names the app and the bridge's document noun.
    @Test func targetGonePills() {
        #expect(LatchDelivery.pillText(.targetGone, pin: pin) == "Latch ended: Obsidian closed the note — text copied")
        var emacs = pin; emacs.method = .emacsServer; emacs.appName = "Emacs"; emacs.documentNoun = "buffer"
        #expect(LatchDelivery.pillText(.targetGone, pin: emacs) == "Latch ended: Emacs closed the buffer — text copied")
        let text = LatchPin(method: .axSelectedText, bundleID: "com.apple.TextEdit", appName: "TextEdit",
                            documentName: "Untitled", handle: "1")
        #expect(LatchDelivery.pillText(.targetGone, pin: text) == "Latch ended: TextEdit closed the document — text copied")
    }
}

@Suite struct EmacsLatchLispTests {
    @Test func insertNeverInterpolatesRawText() {
        let nasty = "\") (delete-file \"x\") (\"\n&-"
        let lisp = EmacsLatchLisp.insert(id: 3, text: nasty)
        #expect(!lisp.contains("delete-file"))
        #expect(lisp.contains(Data(nasty.utf8).base64EncodedString()))
        #expect(lisp.contains("susurro--latch-3"))
    }

    @Test func decodeReplies() {
        func reply(_ s: String) -> String { "-print " + EmacsServerProtocol.quote("\"\(s)\"\n") + "\n" }
        #expect(EmacsLatchLisp.decode(reply: reply("GONE")) == .gone)
        #expect(EmacsLatchLisp.decode(reply: reply("SKIP")) == .skip)
        #expect(EmacsLatchLisp.decode(reply: reply(Data("hé llo".utf8).base64EncodedString())) == .value("hé llo"))
        #expect(EmacsLatchLisp.decode(reply: nil) == .none)
        #expect(EmacsLatchLisp.decode(reply: "-error oops") == .none)
    }

    @Test func markerHasInsertionTypeTAndIsReleased() {
        #expect(EmacsLatchLisp.pin(id: 1).contains("copy-marker (window-point w) t"))
        #expect(EmacsLatchLisp.pin(id: 1).contains("minibufferp"))
        #expect(EmacsLatchLisp.release(id: 1).contains("set-marker susurro--latch-1 nil"))
    }
}

final class FakeLatchTarget: LatchTarget, @unchecked Sendable {
    let pin = LatchPin(method: .emacsServer, bundleID: "org.gnu.Emacs", appName: "Emacs",
                       documentName: "*scratch*", handle: "1")
    var text = "Hello"
    var alive = true
    var reachable = true
    var mangle = false
    var released = false
    func context() -> LatchBridgeReply {
        guard reachable else { return .unavailable }
        return alive ? .value(text) : .gone
    }
    func insert(_ s: String) -> LatchBridgeReply {
        guard reachable else { return .unavailable }
        guard alive else { return .gone }
        text += s
        return .value(mangle ? String(s.dropLast()) : s)
    }
    func release() { released = true }
}

@Suite struct LatchDeliverTests {
    /// Delivery through a (fake) bridge target, verified by read-back.
    struct Case: Sendable, CustomTestStringConvertible {
        var name: String
        var mangle = false, alive = true, reachable = true
        var outcome: LatchDelivery.Outcome
        var contextFailure: LatchDelivery.Outcome?
        var testDescription: String { name }
    }

    @Test(arguments: [
        Case(name: "delivered", outcome: .delivered, contextFailure: nil),
        Case(name: "read-back mismatch", mangle: true, outcome: .failed(.readBackMismatch), contextFailure: nil),
        Case(name: "target gone", alive: false, outcome: .failed(.targetGone), contextFailure: .failed(.targetGone)),
        Case(name: "bridge unavailable", alive: false, reachable: false, outcome: .failed(.bridgeUnavailable),
             contextFailure: .failed(.bridgeUnavailable)),
    ])
    func deliver(_ c: Case) {
        let t = FakeLatchTarget()
        t.mangle = c.mangle; t.alive = c.alive; t.reachable = c.reachable
        #expect(LatchDelivery.contextFailure(t.context()) == c.contextFailure)
        #expect(LatchDelivery.deliver(" world.", to: t) == c.outcome)
        if c.outcome == .delivered { #expect(t.text == "Hello world.") }
    }
}

@Suite struct BridgeIDTests {
    @Test func rawValuesMatchFormerMethods() {
        #expect(BridgeID.obsidianCLI.rawValue == "obsidianCLI")
        #expect(BridgeID.emacsServer.rawValue == "emacsServer")
        #expect(BridgeID.axSelectedText.rawValue == "axSelectedText")
    }

    @Test func unknownIDsDecodeForAFutureRemoteList() throws {
        let json = #"[{"bundleID":"com.example.Editor","method":"vscodeSocket"},{"bundleID":"org.gnu.Emacs","method":"emacsServer"}]"#
        let entries = try JSONDecoder().decode([LatchCapability].self, from: Data(json.utf8))
        #expect(entries.map(\.method) == [BridgeID(rawValue: "vscodeSocket"), .emacsServer])
        // The bundled list round-trips and encodes the bridge by its raw ID.
        let data = try JSONEncoder().encode(LatchAllowlist.bundled.entries)
        #expect(String(decoding: data, as: UTF8.self).contains(#""method":"emacsServer""#))
        #expect(try JSONDecoder().decode([LatchCapability].self, from: data) == LatchAllowlist.bundled.entries)
    }
}
