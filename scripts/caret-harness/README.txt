BEA-914 live repro harness.
Build: swiftc -O -swift-version 5 <PieceTyper.swift with @MainActor stripped> main.swift -o harness
Run with a scratch field focused in the frontmost app: ./harness naive|paced <bundle-id> [chunks]
It aborts if the frontmost app changes. It compares the field AXValue with the expected concatenation.
