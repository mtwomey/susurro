import ApplicationServices
import Foundation

/// Reads a slice of a field's text by UTF-16 offset, in the same coordinates
/// as its selected text range (BEA-951: PieceTyper's proof that a piece
/// landed). Asks for just the slice; fields without the parameterized
/// attribute fall back to their whole value.
public enum AXFieldText {
    public static func string(_ field: AXUIElement, in range: Range<Int>) -> String? {
        guard range.lowerBound >= 0 else { return nil }
        var cf = CFRange(location: range.lowerBound, length: range.count)
        var ref: CFTypeRef?
        if let parameter = AXValueCreate(.cfRange, &cf),
           AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString,
                                                      parameter, &ref) == .success,
           let slice = ref as? String, slice.utf16.count == range.count {
            return slice
        }
        guard let value = value(field) as NSString?, range.upperBound <= value.length else { return nil }
        return value.substring(with: NSRange(location: range.lowerBound, length: range.count))
    }

    public static func length(_ field: AXUIElement) -> Int? {
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(field, kAXNumberOfCharactersAttribute as CFString, &ref) == .success,
           let count = ref as? Int {
            return count
        }
        return value(field)?.utf16.count
    }

    private static func value(_ field: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }
}
