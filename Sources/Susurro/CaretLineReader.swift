import ApplicationServices
import SusurroCore

/// The text between the start of the cursor's own paragraph and the cursor, in
/// a rich web editor (BEA-952).
///
/// Chromium's `AXSelectedTextRange` for a contenteditable is not an offset
/// into its `AXValue`: the two count blank lines and hidden or generated
/// characters differently, so the offset can point into an earlier sentence,
/// and a cursor on a blank line is reported at the end of the line above.
/// Text markers identify the cursor's node itself, so the cursor's own
/// paragraph is read exactly. nil when the element has no text markers, or is
/// a plain text field, whose value and offset do agree.
enum CaretLineReader {
    static func textBeforeCaret(_ field: AXUIElement) -> String? {
        guard isRichWebEditor(field),
              let selection = attribute(field, "AXSelectedTextMarkerRange"),
              CFGetTypeID(selection) == AXTextMarkerRangeGetTypeID() else { return nil }
        let caret = AXTextMarkerRangeCopyStartMarker(selection as! AXTextMarkerRange)
        guard let paragraph = parameterized(field, "AXParagraphTextMarkerRangeForTextMarker", caret),
              CFGetTypeID(paragraph) == AXTextMarkerRangeGetTypeID() else { return nil }
        guard let before = text(field, from: paragraph as! AXTextMarkerRange, to: caret) else { return nil }
        guard before.isEmpty else { return before }
        // Chromium also starts a "paragraph" after an inline link or list
        // marker, so confirm an empty answer with the enclosing block.
        return FieldSnapshot.lineBefore(blockBefore: blockBefore(field, caret: caret) ?? "")
    }

    /// Text before the cursor in the smallest element that has any, climbing
    /// only through elements that sit beside something on the same line
    /// (inline spans, a list marker). nil when the cursor's block really
    /// starts there: what precedes it is above it, in another table cell, or
    /// outside the field.
    private static func blockBefore(_ field: AXUIElement, caret: AXTextMarker) -> String? {
        guard var current = element(parameterized(field, "AXUIElementForTextMarker", caret)) else { return nil }
        for _ in 0..<8 {
            if CFEqual(current, field) { return nil }
            if let range = parameterized(field, "AXTextMarkerRangeForUIElement", current),
               CFGetTypeID(range) == AXTextMarkerRangeGetTypeID(),
               let before = text(field, from: range as! AXTextMarkerRange, to: caret), !before.isEmpty {
                return before
            }
            guard (attribute(current, kAXRoleAttribute) as? String) != (kAXCellRole as String),
                  let parent = element(attribute(current, kAXParentAttribute)), !CFEqual(parent, field)
            else { return nil }
            let siblings = attribute(parent, kAXChildrenAttribute) as? [AXUIElement] ?? []
            if let index = siblings.firstIndex(where: { CFEqual($0, current) }), index > 0 {
                guard let own = frame(current), let previous = frame(siblings[index - 1]),
                      previous.maxY > own.minY + 1 else { return nil }
            }
            current = parent
        }
        return nil
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        guard let ref = attribute(element, "AXFrame"), CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        return AXValueGetValue(ref as! AXValue, .cgRect, &rect) ? rect : nil
    }

    private static func text(_ field: AXUIElement, from range: AXTextMarkerRange, to caret: AXTextMarker) -> String? {
        let start = AXTextMarkerRangeCopyStartMarker(range)
        return parameterized(field, "AXStringForTextMarkerRange", AXTextMarkerRangeCreate(nil, start, caret)) as? String
    }

    private static func element(_ ref: CFTypeRef?) -> AXUIElement? {
        guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    /// A contenteditable: a web element that is editable and is built from
    /// block elements (`AXGroup`, list, …). `<input>` and `<textarea>` have
    /// no such children.
    private static func isRichWebEditor(_ field: AXUIElement) -> Bool {
        guard attribute(field, "AXEditableAncestor") != nil,
              let children = attribute(field, kAXChildrenAttribute) as? [AXUIElement],
              let first = children.first else { return false }
        return (attribute(first, kAXRoleAttribute) as? String) != (kAXStaticTextRole as String)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var ref: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &ref) == .success ? ref : nil
    }

    private static func parameterized(_ element: AXUIElement, _ name: String, _ parameter: CFTypeRef) -> CFTypeRef? {
        var ref: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &ref) == .success ? ref : nil
    }
}
