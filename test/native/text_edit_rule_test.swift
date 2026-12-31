import Foundation

// Runs ios/MobTextEditRule.swift, the `uppercase` + `max_length` decision both
// iOS text fields make on a user's edit. What it does not cover: when the fields
// call it (not under IME marked text, never for a value the screen set) and how
// they move the caret; those are in the renderer and need a device.

var failures = 0

func expect(_ actual: String?, _ expected: String?, _ message: String) {
    if actual != expected {
        print("FAIL: \(message): got \(actual ?? "nil"), expected \(expected ?? "nil")")
        failures += 1
    }
}

@main
enum TextEditRuleTest {
    static func main() {
        let rule = MobTextEditRule.accept

        expect(rule("abc", "ab", false, 0), "abc", "no props: the edit is shown as typed")
        expect(rule("abc", "ab", true, 0), "ABC", "uppercase: the whole text is uppercased")
        expect(rule("aBc d", "", true, 0), "ABC D", "uppercase: a paste is uppercased")

        expect(rule("abcd", "abc", false, 4), "abcd", "max_length: up to the limit")
        expect(rule("abcde", "abcd", false, 4), nil, "max_length: past the limit is rejected")
        expect(rule("abcdx", "abcdef", false, 4), "abcdx",
               "max_length: a longer value the screen set can be shortened")
        expect(rule("abcdefg", "abcdef", false, 4), nil,
               "max_length: but not lengthened")

        // The review's case: uppercase, max_length 4, "ABCD", typing e.
        expect(rule("ABCDe", "ABCD", true, 4), nil,
               "uppercase + max_length: a lowercase character past the limit is rejected")
        expect(rule("ABCe", "ABC", true, 4), "ABCE",
               "uppercase + max_length: a lowercase character within the limit is uppercased")

        // ß uppercases to SS: measured after uppercasing, in one decision.
        expect(rule("ABCß", "ABC", true, 4), nil,
               "uppercase + max_length: an expansion crossing the limit is rejected")
        expect(rule("ABß", "AB", true, 4), "ABSS",
               "uppercase + max_length: an expansion reaching the limit is kept")
        expect(rule("ABCß", "ABC", false, 4), "ABCß", "no uppercase: ß is one unit")
        expect(rule("ABCDEß", "ABCDEFG", true, 4), "ABCDESS",
               "uppercase + max_length: an expansion within an over-long screen value is kept")

        // UTF-16 units, as the web and Android count: an emoji is two.
        expect(rule("abc😀", "abc", false, 4), nil, "max_length counts UTF-16 units")
        expect(rule("ab😀", "ab", false, 4), "ab😀", "an emoji fits in two units")

        let caret = MobTextEditRule.caret
        func expectCaret(_ actual: Int, _ expected: Int, _ message: String) {
            expect(String(actual), String(expected), message)
        }
        expectCaret(caret(2, "abc", "ABC"), 2, "uppercased: the caret stays put")
        expectCaret(caret(3, "abß", "ABSS"), 4, "uppercased: after an expanded character")
        expectCaret(caret(1, "xßy", "XSSY"), 1, "uppercased: before an expanding character")
        expectCaret(caret(4, "ABCD", "ABC"), 3, "put back: the distance from the end is kept")
        expectCaret(caret(9, "ab", "AB"), 2, "a caret past the end is clamped")

        if failures > 0 {
            print("\(failures) failure(s)")
            exit(1)
        }
        print("text_edit_rule_test: ok")
    }
}
