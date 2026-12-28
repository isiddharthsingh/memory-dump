import SwiftUI

/// SwiftUI's own field closes the keyboard on Return, so moving on to the next
/// field makes it drop and come back. This one stays open until the next has it.
/// It also shows and hides a password without losing what was typed.
struct FormInput: UIViewRepresentable {
  enum Purpose {
    case name
    case email(isNew: Bool)
    case password(isNew: Bool, isShown: Bool)
  }

  let purpose: Purpose
  let label: String
  let prompt: String
  @Binding var text: String
  @Binding var isFocused: Bool
  let onReturn: () -> Void

  func makeCoordinator() -> Coordinator { Coordinator(self) }

  func makeUIView(context: Context) -> UITextField {
    let field = UITextField()
    let coordinator = context.coordinator
    field.delegate = coordinator
    field.addAction(
      UIAction { [weak field] _ in
        let typed = field?.text ?? ""
        let before = coordinator.input.text
        guard before != typed else { return }
        coordinator.isFilled = typed.count > before.count + 1
        coordinator.input.text = typed
      }, for: .editingChanged)
    field.autocorrectionType = .no
    field.spellCheckingType = .no
    switch purpose {
    case .name:
      field.autocapitalizationType = .words
      field.returnKeyType = .next
    case .email:
      field.autocapitalizationType = .none
      field.keyboardType = .emailAddress
      field.returnKeyType = .next
    case .password:
      field.isSecureTextEntry = true
      field.autocapitalizationType = .none
      field.smartQuotesType = .no
      field.smartDashesType = .no
      field.smartInsertDeleteType = .no
      field.returnKeyType = .go
    }
    field.font = .preferredFont(forTextStyle: .body)
    field.adjustsFontForContentSizeCategory = true
    field.textColor = .label
    field.tintColor = UIColor(Palette.accent)
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return field
  }

  func updateUIView(_ field: UITextField, context: Context) {
    context.coordinator.input = self
    if field.text != text { field.text = text }
    field.placeholder = prompt
    field.accessibilityLabel = label
    let content: UITextContentType
    switch purpose {
    case .name: content = .name
    case .email(let isNew): content = isNew ? .emailAddress : .username
    case .password(let isNew, let isShown):
      let isTyped = !text.isEmpty && !context.coordinator.isFilled
      content = Self.passwordType(isNew: isNew, isTyped: isTyped, in: field)
      Self.show(isShown, in: field)
    }
    if field.textContentType != content { field.textContentType = content }
    // Only a new wish moves the focus. While another field takes it over, this
    // one still says it has it, and acting on that would grab it back.
    guard isFocused != context.coordinator.wantsFocus else { return }
    context.coordinator.wantsFocus = isFocused
    // Focus reports back through the binding, which can't change during an update.
    Task {
      // Given up a turn later, the focus has gone to the next field and the keyboard stays up.
      if !isFocused { await Task.yield() }
      context.coordinator.matchFocus(of: field)
    }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextField, context: Context) -> CGSize? {
    // The field's own height differs by a point between dots and letters.
    let height = uiView.font.map { ceil($0.lineHeight) } ?? uiView.intrinsicContentSize.height
    return CGSize(width: proposal.width ?? uiView.intrinsicContentSize.width, height: height)
  }

  /// iOS spells out a new password, whatever the eye says, when someone comes
  /// back to its field. Once one is typed and left, it is an ordinary password.
  /// One that iOS filled in stays new, so iOS still saves it.
  static func passwordType(isNew: Bool, isTyped: Bool, in field: UITextField) -> UITextContentType {
    guard isNew else { return .password }
    if field.isFirstResponder, let type = field.textContentType { return type }
    return isTyped ? .password : .newPassword
  }

  /// A field that turns secure while someone types drops its text at the next
  /// key, unless that text was put in after the change.
  static func show(_ isShown: Bool, in field: UITextField) {
    guard field.isSecureTextEntry == isShown else { return }
    field.isSecureTextEntry = !isShown
    guard !isShown, field.isFirstResponder, let typed = field.text, !typed.isEmpty else { return }
    let caret = field.selectedTextRange
    field.text = ""
    field.insertText(typed)
    field.selectedTextRange = caret
  }

  final class Coordinator: NSObject, UITextFieldDelegate {
    var input: FormInput
    /// The text arrived all at once, from a suggestion or a password app.
    var isFilled = false
    var wantsFocus = false

    init(_ input: FormInput) { self.input = input }

    func matchFocus(of field: UITextField) {
      guard input.isFocused != field.isFirstResponder else { return }
      if input.isFocused { reportFocus(field.becomeFirstResponder()) } else { field.resignFirstResponder() }
    }

    func textFieldDidBeginEditing(_ field: UITextField) { reportFocus(true) }

    /// A moment later, so the next field has the focus before this one gives it up.
    func textFieldDidEndEditing(_ field: UITextField) {
      Task { if !field.isFirstResponder { reportFocus(false) } }
    }

    private func reportFocus(_ isFocused: Bool) {
      wantsFocus = isFocused
      input.isFocused = isFocused
    }

    func textFieldShouldReturn(_ field: UITextField) -> Bool {
      input.onReturn()
      return false
    }
  }
}
