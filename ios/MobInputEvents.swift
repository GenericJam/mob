// MobInputEvents.swift — continuous gesture/hover and IME composition bridges.

import Foundation
import SwiftUI
import UIKit

// High-frequency spatial input. Native NIF-side throttling still decides
// which dragging samples cross into BEAM; began/ended boundaries always do.
// Separate simultaneous gestures allow pinch and rotation to be recognised
// together and avoid replacing a ScrollView's own pan gesture.
struct MobContinuousInputModifier: ViewModifier {
    let node: MobNode

    // Retained by SwiftUI, but its plain properties do not publish changes.
    // Gesture callbacks run on the main thread, so this avoids multiple view
    // invalidations per raw sample while remaining stable across node rebuilds.
    @State private var state = GestureState()

    private final class GestureState {
        var pinchActive = false
        var lastScale: CGFloat = 1
        var lastPinchTime: TimeInterval = 0
        var lastPinchVelocity: CGFloat = 0

        var rotationActive = false
        var lastDegrees: CGFloat = 0
        var lastRotationTime: TimeInterval = 0
        var lastRotationVelocity: CGFloat = 0
    }

    private func sampleVelocity(
        current: CGFloat,
        previous: CGFloat,
        now: TimeInterval,
        previousTime: TimeInterval
    ) -> CGFloat {
        let elapsed = now - previousTime
        guard elapsed > 0 else { return 0 }
        return (current - previous) / CGFloat(elapsed)
    }

    func body(content: Content) -> some View {
        content
            .ifLet(node.onPinch != nil ? () : nil) { view, _ in
                view
                    .contentShape(Rectangle())
                    .simultaneousGesture(
                        MagnificationGesture()
                            .onChanged { scale in
                                let now = ProcessInfo.processInfo.systemUptime
                                let phase = state.pinchActive ? "dragging" : "began"
                                let velocity = state.pinchActive
                                    ? sampleVelocity(
                                        current: scale,
                                        previous: state.lastScale,
                                        now: now,
                                        previousTime: state.lastPinchTime
                                    )
                                    : 0

                                state.pinchActive = true
                                state.lastScale = scale
                                state.lastPinchTime = now
                                state.lastPinchVelocity = velocity
                                node.onPinch?(scale, velocity, phase)
                            }
                            .onEnded { scale in
                                node.onPinch?(scale, state.lastPinchVelocity, "ended")
                                state.pinchActive = false
                                state.lastScale = 1
                                state.lastPinchTime = 0
                                state.lastPinchVelocity = 0
                            }
                    )
            }
            .ifLet(node.onRotate != nil ? () : nil) { view, _ in
                view
                    .contentShape(Rectangle())
                    .simultaneousGesture(
                        RotationGesture()
                            .onChanged { angle in
                                let degrees = CGFloat(angle.degrees)
                                let now = ProcessInfo.processInfo.systemUptime
                                let phase = state.rotationActive ? "dragging" : "began"
                                let velocity = state.rotationActive
                                    ? sampleVelocity(
                                        current: degrees,
                                        previous: state.lastDegrees,
                                        now: now,
                                        previousTime: state.lastRotationTime
                                    )
                                    : 0

                                state.rotationActive = true
                                state.lastDegrees = degrees
                                state.lastRotationTime = now
                                state.lastRotationVelocity = velocity
                                node.onRotate?(degrees, velocity, phase)
                            }
                            .onEnded { angle in
                                node.onRotate?(
                                    CGFloat(angle.degrees),
                                    state.lastRotationVelocity,
                                    "ended"
                                )
                                state.rotationActive = false
                                state.lastDegrees = 0
                                state.lastRotationTime = 0
                                state.lastRotationVelocity = 0
                            }
                    )
            }
            .ifLet(node.onPointerMove != nil ? () : nil) { view, _ in
                view
                    .contentShape(Rectangle())
                    .onContinuousHover(coordinateSpace: .local) { phase in
                        switch phase {
                        case .active(let location):
                            node.onPointerMove?(location.x, location.y)
                        case .ended:
                            break
                        }
                    }
            }
    }
}

// Press observation (MOB-380): on_press_in at touch-down, on_press_out when
// that finger lifts or the touch is cancelled. Observes without consuming:
// on_tap, on_long_press, a Button's own action and an enclosing ScrollView's
// pan keep working on the same node. Only attached to nodes with a press prop.
//
// The pairing itself lives native-side (MobNode.onPress / mob_begin_press):
// `begin` sends press_in and hands back the one-shot release that sends the
// matching press_out. This side only has to call that release exactly once
// per touch, whichever way the touch ends, and the view leaving the tree
// mid-press (onDisappear) counts as an end.
//
// iOS 18+: a UIKit recognizer that never recognizes (MobPressRecognizer).
// A SwiftUI `DragGesture(minimumDistance: 0)`, even as a simultaneousGesture,
// stops an enclosing ScrollView from scrolling when the drag starts on the
// node (seen on the iOS 26 simulator), and inside a ScrollView its callbacks
// for a quick tap arrive a frame after the tap's own action. The recognizer
// sees the real touch-down, can't win against anything, and is ended by
// UIKit's own reset on lift, cancel or failure.
// iOS 17 has no UIGestureRecognizerRepresentable, so it keeps the DragGesture
// (a GestureState reset covers cancellation). Unverified there: no iOS 17
// runtime was available, so whether it blocks scrolling on 17 is unknown.
struct MobPressModifier: ViewModifier {
    let begin: () -> (() -> Void)?

    @GestureState private var pressing = false
    // Plain class in @State: survives node rebuilds without publishing a view
    // invalidation per touch (same reasoning as MobContinuousInputModifier).
    @State private var press = MobPressSession()

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .contentShape(Rectangle())
                .gesture(MobPressObserverGesture(session: press, begin: begin))
                .onDisappear { press.end() }
        } else {
            content
                .contentShape(Rectangle())
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0)
                        .updating($pressing) { _, state, _ in state = true }
                        .onChanged { _ in press.start(begin) }
                        .onEnded { _ in press.end() }
                )
                .onChange(of: pressing) { _, isPressing in
                    if !isPressing { press.end() }
                }
                .onDisappear { press.end() }
        }
    }
}

/// One touch's press, at most one at a time. Main thread only.
final class MobPressSession {
    private var active = false
    private var release: (() -> Void)?

    func start(_ begin: () -> (() -> Void)?) {
        guard !active else { return }
        active = true
        release = begin()
    }

    func end() {
        guard active else { return }
        active = false
        let pending = release
        release = nil
        pending?()
    }
}

@available(iOS 18.0, *)
struct MobPressObserverGesture: UIGestureRecognizerRepresentable {
    let session: MobPressSession
    let begin: () -> (() -> Void)?

    func makeUIGestureRecognizer(context: Context) -> MobPressRecognizer {
        let recognizer = MobPressRecognizer()
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: MobPressRecognizer, context: Context) {
        // The latest render's node: its handles are the current generation.
        recognizer.session = session
        recognizer.begin = begin
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}

/// Observes the first finger on its view and never recognizes, so it never
/// cancels, delays or excludes another recognizer or the view's own touches.
final class MobPressRecognizer: UIGestureRecognizer {
    var session: MobPressSession?
    var begin: (() -> (() -> Void)?)?
    private weak var finger: UITouch?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard finger == nil, let touch = touches.first, let begin else { return }
        finger = touch
        session?.start(begin)
    }

    // Ending here, not only in reset(), puts press_out ahead of a tap that the
    // same lift completes: reset() runs after the whole touch event has been
    // delivered, by which time the tap's action has already been sent.
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(touches)
    }

    private func finish(_ touches: Set<UITouch>) {
        guard let finger, touches.contains(finger) else { return }
        session?.end()
        state = .failed
    }

    // UIKit calls this after .failed, and also when it abandons the recognizer
    // for any other reason, so a press that didn't end above still ends here.
    override func reset() {
        super.reset()
        finger = nil
        session?.end()
    }
}

// Per-pointer touch (MOB-518): every finger that lands on the node, with its
// position inside the node. Built like the press recognizer above: a UIKit
// recognizer that never recognizes, recognizes simultaneously with everything
// and neither cancels nor delays touches, so on_tap, on_long_press, press
// in/out and an enclosing ScrollView's pan keep working on the same node.
//
// UIKit binds a UITouch to the recognizers it reached at touchesBegan, so a
// finger that slides onto another on_touch node never reaches that node's
// recognizer: the pointer stays captured by the node it went down on.
//
// The sends happen native-side (MobNode.onTouch / mob_touch_down): the down
// returns one sink per pointer, carrying that pointer's copied routing and
// move throttle. This side only has to end every sink exactly once, whichever
// way its touch ends, the view leaving the tree included.
//
// iOS 18+ only: iOS 17 has no UIGestureRecognizerRepresentable, and a
// DragGesture has no pointer identity and sees one finger per view.
struct MobTouchModifier: ViewModifier {
    let down: (Int64, CGFloat, CGFloat, CGFloat, CGFloat, Int64) -> MobTouchSink?

    // Plain class in @State: survives node rebuilds without publishing a view
    // invalidation per touch (same reasoning as MobPressModifier).
    @State private var tracker = MobTouchTracker()

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .contentShape(Rectangle())
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    tracker.frame = frame
                }
                .gesture(MobTouchObserverGesture(tracker: tracker, down: down))
                .onDisappear { tracker.cancelAll() }
        } else {
            content.onAppear { MobTouchTracker.reportUnsupported() }
        }
    }
}

/// The pointers down on one node and their sinks. Main thread only.
final class MobTouchTracker {
    /// The node's frame in window coordinates, where `UITouch.location(in: nil)`
    /// reports.
    var frame: CGRect = .zero
    var down: ((Int64, CGFloat, CGFloat, CGFloat, CGFloat, Int64) -> MobTouchSink?)?

    private struct Pointer {
        let sink: MobTouchSink
        var last: CGPoint
    }

    private var pointers: [ObjectIdentifier: Pointer] = [:]
    // Shared by every node, so two pointers down at once never share an id.
    private static var lastPointerId: Int64 = 0
    private static var reportedUnsupported = false

    var isEmpty: Bool { pointers.isEmpty }

    static func reportUnsupported() {
        guard !reportedUnsupported else { return }
        reportedUnsupported = true
        NSLog("[Mob] on_touch needs iOS 18 or newer; this node's touches are not reported")
    }

    func began(_ touch: UITouch) {
        let key = ObjectIdentifier(touch)
        guard pointers[key] == nil, let down else { return }
        Self.lastPointerId += 1
        let point = local(touch)
        if let sink = down(Self.lastPointerId, point.x, point.y, frame.width, frame.height,
                           Self.ms(touch.timestamp)) {
            pointers[key] = Pointer(sink: sink, last: point)
        }
    }

    func moved(_ touch: UITouch) {
        let key = ObjectIdentifier(touch)
        guard let pointer = pointers[key] else { return }
        let point = local(touch)
        pointers[key]?.last = point
        pointer.sink(0, point.x, point.y, frame.width, frame.height, Self.ms(touch.timestamp))
    }

    func ended(_ touch: UITouch, cancelled: Bool) {
        guard let pointer = pointers.removeValue(forKey: ObjectIdentifier(touch)) else { return }
        let point = local(touch)
        pointer.sink(cancelled ? 2 : 1, point.x, point.y, frame.width, frame.height,
                     Self.ms(touch.timestamp))
    }

    /// Cancels every pointer still down, at its last known position: the view
    /// left the tree, or UIKit abandoned the recognizer mid-touch.
    func cancelAll() {
        let ts = Self.ms(ProcessInfo.processInfo.systemUptime)
        let live = pointers
        pointers.removeAll()
        for pointer in live.values {
            pointer.sink(2, pointer.last.x, pointer.last.y, frame.width, frame.height, ts)
        }
    }

    private func local(_ touch: UITouch) -> CGPoint {
        let p = touch.location(in: nil)
        return CGPoint(x: p.x - frame.minX, y: p.y - frame.minY)
    }

    // UITouch.timestamp and systemUptime share one clock: seconds since boot,
    // not counting sleep.
    private static func ms(_ seconds: TimeInterval) -> Int64 {
        Int64((seconds * 1000).rounded())
    }
}

@available(iOS 18.0, *)
struct MobTouchObserverGesture: UIGestureRecognizerRepresentable {
    let tracker: MobTouchTracker
    let down: (Int64, CGFloat, CGFloat, CGFloat, CGFloat, Int64) -> MobTouchSink?

    func makeUIGestureRecognizer(context: Context) -> MobTouchRecognizer {
        let recognizer = MobTouchRecognizer()
        recognizer.delegate = context.coordinator
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: MobTouchRecognizer, context: Context) {
        // The latest render's node: its handle is the current generation. A
        // pointer already down keeps sending through the sink it got at its down.
        recognizer.tracker = tracker
        tracker.down = down
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> MobPressObserverGesture.Coordinator {
        MobPressObserverGesture.Coordinator()
    }
}

/// Reports every touch it is given and never recognizes. It fails once its
/// last touch is gone, as the press recognizer does at its lift, so UIKit
/// resets it for the next touch and nothing ever waits on it.
final class MobTouchRecognizer: UIGestureRecognizer {
    var tracker: MobTouchTracker?

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { tracker?.began(touch) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { tracker?.moved(touch) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { tracker?.ended(touch, cancelled: false) }
        failIfIdle()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { tracker?.ended(touch, cancelled: true) }
        failIfIdle()
    }

    private func failIfIdle() {
        if tracker?.isEmpty ?? true { state = .failed }
    }

    // After .failed, and whenever UIKit abandons the recognizer: any pointer
    // still tracked then is cancelled rather than left without an end.
    override func reset() {
        super.reset()
        tracker?.cancelAll()
    }
}

extension MobNode {
    /// `resolvedFont` for the UIKit field (`caret: "end"`, `on_compose`,
    /// single-line `max_length`), from the same props. A custom font is
    /// matched by family plus weight trait: a descriptor that keeps the face's
    /// `.name` would ignore the weight and stay on that face.
    var resolvedUIFont: UIFont {
        let size: CGFloat = textSize > 0 ? textSize : 16.0
        let weight: UIFont.Weight = {
            switch fontWeight {
            case "bold":     return .bold
            case "semibold": return .semibold
            case "medium":   return .medium
            case "light":    return .light
            case "thin":     return .thin
            default:         return .regular
            }
        }()
        let base: UIFont
        let face = MobNode.resolveFontFace(primary: fontFamily)
        if case .named(let name)? = face, let custom = UIFont(name: name, size: size) {
            // No `font_weight`: the named face as-is, so `font: "Inter-Bold"`
            // stays bold rather than matching the family at regular weight.
            if fontWeight == "regular" {
                base = custom
            } else {
                base = UIFont(descriptor: UIFontDescriptor(fontAttributes: [
                    .family: custom.familyName,
                    .traits: [UIFontDescriptor.TraitKey.weight: weight]
                ]), size: size)
            }
        } else if case .system(let design)? = face,
                  let descriptor = UIFont.systemFont(ofSize: size, weight: weight)
                      .fontDescriptor.withDesign(design.uiKitDesign) {
            // A generic family ("monospace"): the system font in that design,
            // as `resolvedFont` draws it.
            base = UIFont(descriptor: descriptor, size: size)
        } else {
            base = .systemFont(ofSize: size, weight: weight)
        }
        guard italic, let descriptor = base.fontDescriptor.withSymbolicTraits(
            base.fontDescriptor.symbolicTraits.union(.traitItalic)
        ) else { return base }
        return UIFont(descriptor: descriptor, size: size)
    }

    /// `textAlignEnum` for UIKit: "right" is the trailing edge, as in SwiftUI
    /// and Android (`TextAlign.End`), so it flips in a right-to-left layout.
    func uiTextAlignment(_ direction: UIUserInterfaceLayoutDirection) -> NSTextAlignment {
        switch textAlign {
        case "center": return .center
        case "right":  return direction == .rightToLeft ? .left : .right
        default:       return .natural
        }
    }
}

// The text field's keyboard and input traits, computed once here for both the
// SwiftUI field (MobTextField in MobRootView.swift) and the UIKit one below, so
// the two cannot disagree.
extension MobNode {
    var uiKeyboardType: UIKeyboardType {
        switch keyboardTypeStr {
        case "number":  return .numberPad
        case "decimal": return .decimalPad
        case "email":   return .emailAddress
        case "phone":   return .phonePad
        case "url":     return .URL
        default:        return .default
        }
    }

    var uiReturnKeyType: UIReturnKeyType {
        switch returnKeyStr {
        case "next":   return .next
        case "go":     return .go
        case "search": return .search
        case "send":   return .send
        default:       return .done
        }
    }

    var submitLabel: SubmitLabel {
        switch returnKeyStr {
        case "next":   return .next
        case "go":     return .go
        case "search": return .search
        case "send":   return .send
        default:       return .done
        }
    }

    // Maps the `text_content_type` prop into UITextContentType. Only the values
    // we've had a concrete ask for are enumerated; adding a case here + a native
    // format test is trivial when a new value shows up. Empty string / unknown =
    // nil (no hint, iOS's default heuristic).
    //
    // one_time_code: the flagship pairing. Set on a text field, iOS surfaces an
    //   SMS-received code in the QuickType bar above the keyboard. Pairs with
    //   mob_sms's SMS Retriever on Android for a cross-platform OTP flow.
    var uiTextContentType: UITextContentType? {
        switch textContentTypeStr {
        case "one_time_code":  return .oneTimeCode
        case "username":       return .username
        case "password":       return .password
        case "email_address":  return .emailAddress
        case "telephone_number": return .telephoneNumber
        default:               return nil
        }
    }

    /// An address is typed literally: the email and url keyboards get neither
    /// capitals nor autocorrect.
    private var literalKeyboard: Bool { keyboardTypeStr == "email" || keyboardTypeStr == "url" }

    /// `uppercase` wins over everything; `autocapitalize: :none` and the
    /// literal keyboards turn capitals off; otherwise sentences, iOS's default.
    var uiAutocapitalization: UITextAutocapitalizationType {
        if uppercase { return .allCharacters }
        return literalKeyboard || autocapitalizeNone ? .none : .sentences
    }

    var textInputAutocapitalization: TextInputAutocapitalization {
        switch uiAutocapitalization {
        case .allCharacters: return .characters
        case .none:          return .never
        default:             return .sentences
        }
    }

    /// `autocorrect: false`, or a field whose text autocorrect would mangle.
    var autocorrectionDisabled: Bool { uppercase || literalKeyboard || autocorrectOff }
}

extension UIResponder {
    private static weak var mobFirstResponder: UIResponder?

    /// Whether the focused text input holds IME marked text. SwiftUI's
    /// TextField does not expose its markedTextRange, so this asks the first
    /// responder, found by sending it an action.
    static var mobFocusedInputIsComposing: Bool {
        mobFirstResponder = nil
        UIApplication.shared.sendAction(#selector(mobCaptureFirstResponder), to: nil, from: nil, for: nil)
        return (mobFirstResponder as? UITextInput)?.markedTextRange != nil
    }

    @objc private func mobCaptureFirstResponder() {
        UIResponder.mobFirstResponder = self
    }
}

// SwiftUI's TextField does not expose UITextInput.markedTextRange or (before
// iOS 18) the selection, and cannot reject an edit before it lands. Opt into a
// UIKit-backed field for on_compose, `caret: "end"` and single-line
// `max_length`; other fields keep the SwiftUI implementation.
struct MobComposingTextField: UIViewRepresentable {
    let node: MobNode
    let placeholder: String
    @Binding var text: String
    let isFocused: Bool
    let onBeginEditing: () -> Void
    /// Delivers the final native text and requested terminal events as one
    /// routing transaction. The NIF snapshots every route before change can
    /// trigger a repaint.
    let onFinalize: (String, Bool, Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField(frame: .zero)
        // No chrome of its own: MobTextField draws the node's background,
        // border, radius and padding around it, as for the SwiftUI field.
        field.borderStyle = .none
        field.delegate = context.coordinator
        field.addTarget(
            context.coordinator,
            action: #selector(Coordinator.textDidChange(_:)),
            for: .editingChanged
        )
        // The SwiftUI fields' keyboard toolbar Done button does not reach a
        // UIKit field, and a number pad has no return key: without this a
        // `caret: "end"` OTP or a capped numeric field could not be dismissed.
        let toolbar = UIToolbar()
        toolbar.items = [
            UIBarButtonItem(systemItem: .flexibleSpace),
            UIBarButtonItem(
                title: "Done", style: .done, target: context.coordinator,
                action: #selector(Coordinator.done)
            )
        ]
        toolbar.sizeToFit()
        field.inputAccessoryView = toolbar
        context.coordinator.field = field
        configure(field)
        context.coordinator.synchronizeProgrammaticText(text)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        configure(field)

        // Never replace marked text underneath an active IME. MobTextField
        // already defers controlled-value re-seeds while focused; this guard
        // also protects against a parent update racing the native callback.
        if field.markedTextRange == nil && field.text != text {
            field.text = text
            context.coordinator.synchronizeProgrammaticText(text)
        }

        if isFocused && !field.isFirstResponder {
            field.becomeFirstResponder()
        } else if !isFocused && field.isFirstResponder {
            field.resignFirstResponder()
        }
    }

    private func configure(_ field: UITextField) {
        // SwiftUI's input-trait modifiers (.keyboardType, .textContentType, ...)
        // do NOT propagate to a UITextField wrapped in a UIViewRepresentable, so
        // the same traits are set on it here. A nil content type = no hint.
        field.keyboardType = node.uiKeyboardType
        field.returnKeyType = node.uiReturnKeyType
        field.textContentType = node.uiTextContentType
        field.isSecureTextEntry = node.isSecure
        field.autocapitalizationType = node.uiAutocapitalization
        // Spell-check underlines go with autocorrect.
        field.autocorrectionType = node.autocorrectionDisabled ? .no : .default
        field.spellCheckingType = node.autocorrectionDisabled ? .no : .default
        // nil keeps UIKit's default, the placeholder, as the SwiftUI field does.
        field.accessibilityLabel = node.accessibilityLabel

        // The same type and colour props the SwiftUI field takes through
        // modifiers, which do not reach a wrapped UIKit view (MOB-237). Not
        // while the IME holds marked text: restyling under a composition can
        // break it, and the props cannot have changed mid-composition anyway.
        guard field.markedTextRange == nil else { return }
        // `font` and `textColor` are set before `defaultTextAttributes`, which
        // is read-modify-write so they survive the kerning.
        let font = node.resolvedUIFont
        let color = node.textColor ?? .label
        if field.font != font { field.font = font }
        field.textColor = node.disabled ? color.withAlphaComponent(color.cgColor.alpha * 0.38) : color
        if field.defaultTextAttributes[.kern] as? CGFloat != node.letterSpacing {
            field.defaultTextAttributes[.kern] = node.letterSpacing
        }
        field.textAlignment = node.uiTextAlignment(field.effectiveUserInterfaceLayoutDirection)
        // The caret follows the text unless told otherwise; nil keeps the
        // system accent. See MobTextField.caretColor.
        field.tintColor = node.caretColor ?? node.textColor
        field.isEnabled = !node.disabled
        if let placeholderColor = node.placeholderColor {
            let attributed = NSAttributedString(
                string: placeholder,
                attributes: [.foregroundColor: placeholderColor, .font: font, .kern: node.letterSpacing]
            )
            if field.attributedPlaceholder != attributed { field.attributedPlaceholder = attributed }
        } else {
            field.placeholder = placeholder
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: MobComposingTextField
        private var composing = false
        private var lastMarkedText = ""
        private var textBeforeComposition = ""
        private var lastFullText: String
        private var finalizedBeforeEnd = false
        // Set while this coordinator inserts text MobTextEditRule already
        // decided, so the delegate does not judge it a second time.
        private var applyingRule = false

        init(parent: MobComposingTextField) {
            self.parent = parent
            lastFullText = parent.text
        }

        func synchronizeProgrammaticText(_ text: String) {
            guard !composing else { return }
            lastFullText = text
        }

        @objc func textDidChange(_ textField: UITextField) {
            let base = lastFullText
            let wasComposing = composing
            observeComposition(in: textField)
            // Text that arrived without shouldChangeCharactersIn (dictation)
            // gets the same rule; a committed composition got it in
            // observeComposition.
            if !wasComposing, textField.markedTextRange == nil {
                applyRule(in: textField, over: base)
            }

            let current = textField.text ?? ""
            lastFullText = current
            if parent.text != current {
                parent.text = current
            }
        }

        func textFieldDidChangeSelection(_ textField: UITextField) {
            // Some IMEs change markedTextRange before UIControl emits
            // editingChanged. Observing both hooks makes phase transitions
            // reliable; identical marked text is deduplicated below.
            observeComposition(in: textField)
            pinCaret(in: textField)
        }

        func textField(
            _ textField: UITextField,
            shouldChangeCharactersIn range: NSRange,
            replacementString string: String
        ) -> Bool {
            // `uppercase` and `max_length` on the text this edit would produce,
            // in one pass (MobTextEditRule): an over-long edit is rejected
            // outright, as on Android and the web. Under IME marked text only
            // the length is checked, since rewriting it would break the
            // composition; textDidChange uppercases the commit. (A romaji
            // keyboard's first letter starts no composition yet, so an
            // uppercase field takes it as a Latin capital.)
            let node = parent.node
            guard !applyingRule, node.uppercase || node.maxLength > 0 else { return true }
            let uppercase = node.uppercase && textField.markedTextRange == nil
            let replacement = uppercase ? string.uppercased() : string
            let current = textField.text ?? ""
            let proposed = (current as NSString).replacingCharacters(in: range, with: replacement)
            guard MobTextEditRule.accept(
                proposed, over: current, uppercase: uppercase, maxLength: node.maxLength
            ) != nil else { return false }
            guard replacement != string,
                  let start = textField.position(from: textField.beginningOfDocument, offset: range.location),
                  let end = textField.position(from: start, offset: range.length),
                  let textRange = textField.textRange(from: start, to: end)
            else { return true }
            // The uppercased text goes in through UITextInput instead, so it is
            // undoable and leaves the caret after it. textDidChange reports it
            // (again harmlessly if UIKit already did) and uppercases the rest.
            insert(replacement, at: textRange, in: textField)
            textDidChange(textField)
            return false
        }

        // MobTextEditRule for text that bypassed the delegate, judged as one
        // edit of `base`: uppercased, or `base` put back when over-long.
        private func applyRule(in textField: UITextField, over base: String) {
            let node = parent.node
            guard !applyingRule, node.uppercase || node.maxLength > 0 else { return }
            let proposed = textField.text ?? ""
            let accepted = MobTextEditRule.accept(
                proposed, over: base, uppercase: node.uppercase, maxLength: node.maxLength
            ) ?? base
            guard accepted != proposed else { return }
            let caret = textField.selectedTextRange.map {
                textField.offset(from: textField.beginningOfDocument, to: $0.end)
            } ?? proposed.utf16.count
            show(accepted, in: textField, caret: MobTextEditRule.caret(caret, in: proposed, accepted: accepted))
        }

        private func insert(_ text: String, at range: UITextRange, in textField: UITextField) {
            applyingRule = true
            textField.replace(range, withText: text)
            applyingRule = false
        }

        // Replaces the whole text with what MobTextEditRule decided, undoably,
        // the caret at the UTF-16 offset MobTextEditRule.caret gave.
        private func show(_ text: String, in textField: UITextField, caret: Int) {
            if let all = textField.textRange(from: textField.beginningOfDocument, to: textField.endOfDocument) {
                insert(text, at: all, in: textField)
            }
            if let position = textField.position(from: textField.beginningOfDocument, offset: caret) {
                textField.selectedTextRange = textField.textRange(from: position, to: position)
            }
        }

        // `caret: "end"`: whatever a tap or drag selects, the insertion point
        // goes back to the end, so a segmented code input never inserts in
        // front of the digits it already has. Marked text is left alone; the
        // IME owns the selection while composing. A whole-text selection is
        // left alone too, so select-all then delete (and the test harness's
        // clear_text) still clears the field. The assignment re-enters here
        // once, then finds the caret already at the end.
        private func pinCaret(in textField: UITextField) {
            guard parent.node.caretAtEnd, textField.markedTextRange == nil else { return }
            let start = textField.beginningOfDocument
            let end = textField.endOfDocument
            if let selected = textField.selectedTextRange {
                let atEnd = selected.isEmpty && textField.compare(selected.start, to: end) == .orderedSame
                let wholeText = textField.compare(selected.start, to: start) == .orderedSame
                    && textField.compare(selected.end, to: end) == .orderedSame
                if atEnd || wholeText { return }
            }
            textField.selectedTextRange = textField.textRange(from: end, to: end)
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            if !parent.isFocused { parent.onBeginEditing() }
            // The focusing tap placed the caret before this runs; UIKit can
            // also re-place it after, which didChangeSelection catches.
            pinCaret(in: textField)
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            if finalizedBeforeEnd {
                finalizedBeforeEnd = false
            } else {
                finalize(in: textField, submit: false, blur: true)
            }
        }

        weak var field: UITextField?

        @objc func done() {
            field?.resignFirstResponder()
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            // A return can retire the field immediately. Snapshot final change,
            // submit and (when closing) blur before delivering the first one.
            let closes = parent.node.returnKeyStr != "next"
            finalize(in: textField, submit: true, blur: closes)
            guard closes else { return false }
            finalizedBeforeEnd = true
            textField.resignFirstResponder()
            return true
        }

        private func finalize(in textField: UITextField, submit: Bool, blur: Bool) {
            observeComposition(in: textField)
            let current = textField.text ?? ""
            lastFullText = current
            if parent.text != current { parent.text = current }
            parent.onFinalize(current, submit, blur)
        }

        private func observeComposition(in textField: UITextField) {
            if let range = textField.markedTextRange {
                let markedText = textField.text(in: range) ?? ""

                if !composing {
                    composing = true
                    textBeforeComposition = lastFullText
                    lastMarkedText = markedText
                    parent.node.onCompose?(markedText, "began")
                } else if markedText != lastMarkedText {
                    lastMarkedText = markedText
                    parent.node.onCompose?(markedText, "updating")
                }

                return
            }

            guard composing else { return }

            let current = textField.text ?? ""
            let committedText = Self.insertedText(from: textBeforeComposition, to: current)
            if committedText.isEmpty {
                parent.node.onCompose?("", "cancelled")
            } else {
                parent.node.onCompose?(committedText, "committed")
            }

            composing = false
            let base = textBeforeComposition
            lastMarkedText = ""
            textBeforeComposition = ""
            // The commit is one edit of the text before the composition,
            // whichever hook sees it end first.
            applyRule(in: textField, over: base)
            lastFullText = textField.text ?? ""
            if parent.text != lastFullText { parent.text = lastFullText }
        }

        // Return only the graphemes introduced by the IME, rather than the
        // entire field value. CollectionDifference offsets are sorted because
        // replacement edits can report removals and insertions interleaved.
        private static func insertedText(from before: String, to after: String) -> String {
            let inserted = after.difference(from: before).compactMap { change -> (Int, Character)? in
                guard case let .insert(offset, character, _) = change else { return nil }
                return (offset, character)
            }

            return String(inserted.sorted { $0.0 < $1.0 }.map { $0.1 })
        }
    }
}
