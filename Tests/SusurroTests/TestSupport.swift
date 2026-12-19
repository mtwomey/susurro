import Foundation

/// The package root (this file sits at Tests/SusurroTests/TestSupport.swift),
/// so fixture paths don't depend on how deep a test file is nested.
let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
