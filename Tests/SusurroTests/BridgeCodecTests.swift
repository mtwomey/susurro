import Testing
@testable import SusurroCore

@Suite struct BridgeCodecConstantsTests {
    /// The exact read-path Lisp shipped before the move (BEA-691 step 1).
    @Test func emacsReadLispUnchanged() {
        let expected = """
        (let* ((w (selected-window)) (b (window-buffer w))) \
        (if (minibufferp b) "SKIP" \
        (with-current-buffer b (let ((p (window-point w))) \
        (base64-encode-string (encode-coding-string \
        (buffer-substring-no-properties (max (point-min) (- p 200)) p) 'utf-8) t)))))
        """
        #expect(EmacsReadLisp.textBeforeCursor(maxChars: 200) == expected)
    }
}
