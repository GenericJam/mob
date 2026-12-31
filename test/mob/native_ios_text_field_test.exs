# These source-contract tests guard iOS text-field behavior that host-side
# Elixir cannot execute (MOB-237). Simulator evidence is in the PR.
# credo:disable-for-this-file Jump.CredoChecks.VacuousTest
defmodule Mob.NativeIOSTextFieldTest do
  use ExUnit.Case, async: true

  alias Mob.Test.NativeSource

  @ios Path.expand("../../ios", __DIR__)
  @nif Path.join(@ios, "mob_nif.m") |> File.read!()
  @root_swift Path.join(@ios, "MobRootView.swift") |> File.read!() |> NativeSource.code_only()
  @input_swift Path.join(@ios, "MobInputEvents.swift") |> File.read!() |> NativeSource.code_only()

  defp text_field,
    do:
      NativeSource.region(
        @root_swift,
        "private struct MobTextField: View {",
        "private struct MobToggle"
      )

  defp uikit_field,
    do:
      NativeSource.region(
        @input_swift,
        "struct MobComposingTextField: UIViewRepresentable {",
        "private static func insertedText"
      )

  defp node_builder do
    @nif
    |> NativeSource.region(
      "static MobNode *mob_node_from_dict(NSDictionary *dict) {",
      "static ERL_NIF_TERM nif_exit_app"
    )
    |> NativeSource.code_only(:objc)
  end

  test "the native boundary parses the text-field props Android honours" do
    slots =
      @nif
      |> NativeSource.region(
        "static NSDictionary<NSString *, NSNumber *> *mob_prop_slots(void) {",
        "static MobNode *mob_node_from_dict(NSDictionary *dict) {"
      )
      |> NativeSource.code_only(:objc)

    for prop <-
          ~w(caret caret_color enabled lines max_length uppercase autocapitalize autocorrect) do
      assert slots =~ ~s|[MOB_PROP_#{prop}] = @"#{prop}"|
    end

    builder = node_builder()
    assert builder =~ "node.caretColor = color_from_argb("
    assert builder =~ ~s|node.caretAtEnd = [caret isEqualToString:@"end"]|
    assert builder =~ "node.maxLength = [maxLength integerValue]"
    assert builder =~ "node.textFieldLines = [lines integerValue]"
    assert builder =~ ~r/!\[enabled boolValue\]\) \{\s*node\.disabled = YES;/
  end

  test "`enabled: false` disables text fields only" do
    [before, field_block] =
      String.split(node_builder(), "id enabled = pv[MOB_PROP_enabled]", parts: 2)

    assert before =~ ~r/if \(node\.nodeType == MobNodeTypeTextField\) \{\s*\z/
    assert field_block =~ ~r/\A;\s*if \(\[enabled isKindOfClass/
  end

  test "the SwiftUI field draws the node's chrome instead of the system's" do
    field = text_field()
    refute field =~ ".roundedBorder"
    assert field =~ ".textFieldStyle(.plain)"
    assert field =~ ".font(node.resolvedFont)"
    assert field =~ ".kerning(node.letterSpacing)"
    assert field =~ ".foregroundStyle(textColor)"
    assert field =~ ".tint(caretColor)"
    assert field =~ ".multilineTextAlignment(node.textAlignEnum)"
    assert field =~ ".disabled(node.disabled)"
    assert field =~ "(node.caretColor ?? node.textColor)"

    assert field =~
             ~r/RoundedRectangle\(cornerRadius: node\.cornerRadius\)\s*\.fill\(node\.backgroundColor/

    assert field =~ ~r/\.stroke\(node\.borderColor.*lineWidth: node\.borderWidth\)/s
    assert field =~ "prompt.foregroundColor(Color(color))"
    assert field =~ ".lineLimit(node.textFieldLines, reservesSpace: true)"
  end

  test "both fields decide uppercase and max_length in one pass, not under marked text" do
    field = text_field()
    # A value the screen set is deduplicated before the rule: never
    # uppercased, capped or echoed back as on_change.
    assert field =~
             ~r/guard newValue != lastSentText else \{ return \}\s*let composing = UIResponder\.mobFocusedInputIsComposing/

    # Length on every change, marked text or not; uppercase only outside it.
    assert field =~
             ~r/MobTextEditRule\.accept\(\s*newValue, over: oldValue, uppercase: node\.uppercase && !composing, maxLength: node\.maxLength\s*\) else \{\s*text = oldValue\s*return/

    # A composition committed unchanged sends no onChange; blur uppercases it.
    assert field =~ "uppercasePending = node.uppercase && composing"
    assert field =~ ~r/if uppercasePending, let upper = MobTextEditRule\.accept\(/

    uikit = uikit_field()
    assert uikit =~ "let uppercase = node.uppercase && textField.markedTextRange == nil"
    # Undoable: through UITextInput, not a `text` assignment.
    assert uikit =~ "textField.replace(range, withText: text)"
    refute uikit =~ "textField.text = text"
    # Dictation and committed compositions get the same rule, max_length alone too.
    assert uikit =~ "guard !applyingRule, node.uppercase || node.maxLength > 0 else { return }"
    # A commit is judged against the text before the composition, whichever
    # hook (editingChanged or didChangeSelection) sees it end.
    assert uikit =~
             ~r/let base = textBeforeComposition\s*lastMarkedText = ""\s*textBeforeComposition = ""\s*applyRule\(in: textField, over: base\)/
  end

  test "both fields take their input traits from one MobNode extension" do
    field = text_field()
    uikit = uikit_field()
    assert field =~ ".textInputAutocapitalization(node.textInputAutocapitalization)"
    assert field =~ ".autocorrectionDisabled(node.autocorrectionDisabled)"
    assert uikit =~ "field.autocapitalizationType = node.uiAutocapitalization"
    assert uikit =~ "field.autocorrectionType = node.autocorrectionDisabled ? .no : .default"
    # The email and url keyboards both type literally, in either field.
    assert @input_swift =~
             ~s|private var literalKeyboard: Bool { keyboardTypeStr == "email" \|\| keyboardTypeStr == "url" }|
  end

  test "caret: end routes to the UIKit field, which pins the caret" do
    # Single-line max_length too: a SwiftUI rollback can leave the rejected
    # character on screen (seen on the simulator: max 5 accepted "123458").
    assert text_field() =~ "let singleLine = node.textFieldLines <= 1 || node.isSecure"

    assert text_field() =~
             "if node.onCompose != nil || node.caretAtEnd || ((node.maxLength > 0 || node.uppercase) && singleLine) {"

    uikit = uikit_field()
    assert uikit =~ "guard parent.node.caretAtEnd, textField.markedTextRange == nil"
    assert uikit =~ "textField.selectedTextRange = textField.textRange(from: end, to: end)"
    # Select-all survives, so select-all + delete and clear_text still clear.
    assert uikit =~ "if atEnd || wholeText { return }"
    assert uikit =~ ~r/func textFieldDidChangeSelection.*pinCaret\(in: textField\)/s
    assert uikit =~ ~r/func textFieldDidBeginEditing.*pinCaret\(in: textField\)/s
  end

  test "the UIKit field takes the same style props and max_length" do
    uikit = uikit_field()
    assert uikit =~ "field.borderStyle = .none"
    refute uikit =~ ".roundedRect"
    assert uikit =~ "let font = node.resolvedUIFont"
    assert uikit =~ "if field.font != font { field.font = font }"
    # Never restyle under an IME composition.
    assert uikit =~
             ~r/guard field\.markedTextRange == nil else \{ return \}\s*let font = node\.resolvedUIFont/

    assert uikit =~ "color.withAlphaComponent(color.cgColor.alpha * 0.38)"
    assert uikit =~ "field.defaultTextAttributes[.kern] = node.letterSpacing"

    assert uikit =~
             "field.textAlignment = node.uiTextAlignment(field.effectiveUserInterfaceLayoutDirection)"

    assert uikit =~ "field.tintColor = node.caretColor ?? node.textColor"
    assert uikit =~ "field.isEnabled = !node.disabled"
    assert uikit =~ "[.foregroundColor: placeholderColor, .font: font, .kern: node.letterSpacing]"
    # A number pad has no return key; without the accessory Done a pinned
    # OTP or capped numeric field could never be dismissed.
    assert uikit =~ "field.inputAccessoryView = toolbar"
    assert uikit =~ ~r/@objc func done\(\) \{\s*field\?\.resignFirstResponder\(\)/
  end

  test "UIKit text matches SwiftUI: custom font weight by family, right is trailing" do
    helpers =
      NativeSource.region(@input_swift, "extension MobNode {", "struct MobComposingTextField")

    # A descriptor keeping the face's .name ignores the weight trait.
    assert helpers =~ ".family: custom.familyName"
    refute helpers =~ "custom.fontDescriptor.addingAttributes"
    # Without font_weight a named face (font: "Inter-Bold") is used as-is.
    assert helpers =~ ~r/if fontWeight == "regular" \{\s*base = custom/
    # The SwiftUI path too: `.weight(.regular)` turned AvenirNext-Bold regular.
    assert @root_swift =~ ~s|if fontWeight != "regular" { font = font.weight(weight) }|
    assert helpers =~ ~s|case "right":  return direction == .rightToLeft ? .left : .right|
  end
end
