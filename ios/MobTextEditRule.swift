import Foundation

// `uppercase` and `max_length` applied to a user's edit of a text field, in one
// pass. Both iOS fields use it (MobTextField in MobRootView.swift for
// multi-line fields, MobComposingTextField in MobInputEvents.swift for the rest),
// and Android's MobTextField applies the same rule (mobTextEdit in mob_new's
// MobBridge.kt). Pure, so test/native/text_edit_rule_test.swift runs it on the
// host.
//
// The text is uppercased first and `max_length` measures the result, in UTF-16
// units, as the web counts: a character that expands when uppercased (ß → SS)
// and so crosses the limit is rejected like any other over-long edit. Only a
// lengthening edit is rejected, so a longer value the screen set can still be
// shortened. Values the screen sets never come through here: both props apply
// to what the user types.
enum MobTextEditRule {
    /// The text to show for the user's edit of `old` into `proposed`, or nil to
    /// reject the edit and keep `old`.
    static func accept(_ proposed: String, over old: String, uppercase: Bool, maxLength: Int) -> String? {
        let text = uppercase ? proposed.uppercased() : proposed
        let length = text.utf16.count
        if maxLength > 0, length > maxLength, length > old.utf16.count { return nil }
        return text
    }

    /// Where the caret goes in `accepted`, the text shown for `proposed`, given
    /// its UTF-16 offset `caret` in `proposed`. Uppercased, it stays after the
    /// same character, even where characters before or after it expanded
    /// (ß → SS); otherwise (an edit put back) it keeps its distance from the end.
    static func caret(_ caret: Int, in proposed: String, accepted: String) -> Int {
        let proposed = proposed as NSString
        let caret = min(max(caret, 0), proposed.length)
        if accepted == (proposed as String).uppercased() {
            return proposed.substring(to: caret).uppercased().utf16.count
        }
        return max(0, accepted.utf16.count - (proposed.length - caret))
    }
}
