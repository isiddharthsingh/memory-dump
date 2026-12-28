import SwiftUI

struct SignInView: View {
  @Environment(AppModel.self) private var app
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.dynamicTypeSize) private var typeSize
  @Environment(\.scenePhase) private var scenePhase
  @State private var creating = false
  @State private var name = ""
  @State private var phone = ""
  @State private var country = DialCode.local
  @State private var email = ""
  @State private var password = ""
  @State private var busy = false
  @State private var problem: Problem?
  @State private var refusals = 0
  @State private var hasOpened = false
  @State private var typing: Input?
  @FocusState private var isTypingPhone: Bool

  enum Input: Hashable {
    case name, email, password, phone
  }

  private struct Problem: Equatable {
    let message: String
    var isPassword = false
  }

  private struct Stage: Equatable {
    let creating: Bool
    let isFolded: Bool
    let problem: Problem?
  }

  /// The first field still to fill in, which is where Go leads until nothing is missing.
  static func missing(creating: Bool, name: String, email: String, password: String) -> Input? {
    if creating, name.trimmingCharacters(in: .whitespaces).isEmpty { return .name }
    if email.isEmpty { return .email }
    return password.isEmpty ? .password : nil
  }

  /// Too short for the picture and the form together, such as an iPhone SE.
  static func isShort(_ height: CGFloat) -> Bool { height < 740 }

  private var missing: Input? {
    Self.missing(creating: creating, name: name, email: email, password: password)
  }

  private var active: Input? { isTypingPhone ? .phone : typing }

  private var passwordProblem: String? { problem?.isPassword == true ? problem?.message : nil }
  private var otherProblem: String? { problem?.isPassword == false ? problem?.message : nil }

  private static let submitButton = "submit"
  private static let widest: CGFloat = 440
  private static let margin: CGFloat = 24

  var body: some View {
    GeometryReader { window in
      let insets = window.safeAreaInsets
      let height = window.size.height + insets.top + insets.bottom
      let isShort = Self.isShort(height) || typeSize.isAccessibilitySize
      let isWide = window.size.width > 600
      // Kept in the middle of what the keyboard leaves, the form would slide
      // from under the finger when a press on the button closes the keyboard.
      let isRaised = isWide && active != nil
      let width = max(0, min(window.size.width, Self.widest) - Self.margin * 2)
      ScrollViewReader { proxy in
        ScrollView {
          form(width: width, isShort: isShort)
            .frame(width: width)
            .padding(.top, isRaised ? height * 0.12 : 0)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity, minHeight: window.size.height, alignment: isWide && !isRaised ? .center : .top)
            .animation(reduceMotion ? Motion.still : Motion.layout, value: isRaised)
        }
        // On a small phone the form scrolls up, and the clock would sit on it.
        .overlay(alignment: .top) {
          Color.clear.frame(height: 0).background(Palette.ground, ignoresSafeAreaEdges: .top)
        }
        // Swiping the keyboard away needs something to pull on.
        .scrollBounceBehavior(active == nil ? .basedOnSize : .always)
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: problem) {
          if problem != nil { showSubmit(proxy) }
        }
        .onChange(of: active) { before, now in
          if before != nil, now == .password || now == .phone { showSubmitWhileTyping(proxy) }
        }
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.visibleRect.height }) { before, now in
          if now < before, active == .password || active == .phone { showSubmitWhileTyping(proxy) }
        }
      }
    }
    .background(Palette.ground)
    .task(id: scenePhase) {
      guard scenePhase == .active, !hasOpened else { return }
      // Long enough to see the icon before it opens.
      do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
      withAnimation(reduceMotion ? nil : Motion.open) { hasOpened = true }
    }
    .onChange(of: email) { clearRefusal() }
    .onChange(of: password) { clearRefusal() }
  }

  private func pose(isFolded: Bool) -> SignInArt.Pose {
    if isFolded { return .folded }
    if creating { return .closed }
    return hasOpened || reduceMotion ? .open : .icon
  }

  private func form(width: CGFloat, isShort: Bool) -> some View {
    let isFolded = isShort || active != nil
    let shrinks = isFolded && !typeSize.isAccessibilitySize
    return VStack(alignment: .leading, spacing: 0) {
      SignInArt(pose: pose(isFolded: isFolded), width: width)
        .visualEffect { art, place in
          art.opacity(1 + min(0, max(-1, place.frame(in: .scrollView).minY / 10)))
        }
        .padding(.top, isShort ? 14 : isFolded ? 8 : creating ? 36 : 52)
        .padding(.bottom, isFolded ? 10 : creating ? 20 : 34)
      SignInHeading(creating: creating, isSmall: shrinks)
        .padding(.bottom, isFolded || creating ? 16 : 20)

      Drawer(isOpen: creating) {
        FormField(label: "Name", isFocused: active == .name) {
          FormInput(
            purpose: .name, label: "Name", prompt: "Jane Doe", text: $name, isFocused: isTyping(.name)
          ) { move(to: .email) }
        }
        .onTapGesture { move(to: .name) }
        .padding(.bottom, 10)
      }
      FormField(label: "Email", isFocused: active == .email) {
        FormInput(
          purpose: .email(isNew: creating), label: "Email", prompt: "you@example.com", text: $email,
          isFocused: isTyping(.email)
        ) { move(to: .password) }
      }
      .onTapGesture { move(to: .email) }
      PasswordField(
        password: $password, isFocused: isTyping(.password), isActive: active == .password, creating: creating,
        isRefused: passwordProblem != nil, onGo: go
      )
      .modifier(Shake(count: refusals))
      .padding(.top, 10)
      Drawer(isOpen: passwordProblem != nil, wait: 0.09) {
        Text(passwordProblem ?? "")
          .font(.footnote)
          .foregroundStyle(Palette.failed)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 16)
          .padding(.top, 6)
      }
      Drawer(isOpen: creating) {
        FormField(label: "Phone (optional)", isFocused: active == .phone, hidesLabel: false) {
          PhoneField(country: $country, phone: $phone)
            .submitLabel(.go)
            .focused($isTypingPhone)
            .onSubmit(go)
        }
        .onTapGesture { move(to: .phone) }
        .padding(.top, 10)
      }
      Drawer(isOpen: otherProblem != nil, wait: 0.09) {
        ErrorNotice(
          title: creating ? "Couldn’t create your account" : "Couldn’t sign you in", detail: otherProblem ?? ""
        )
        .padding(.top, 10)
      }

      SubmitButton(creating: creating, isBusy: busy, isReady: missing == nil) { Task { await submit() } }
        .padding(.top, 14)
        .padding(.bottom, 10)
        .id(Self.submitButton)
      Drawer(isOpen: creating) { Agreement() }
      ModeSwitch(creating: creating) { switchMode() }
        .disabled(busy)
    }
    .animation(
      reduceMotion ? Motion.still : Motion.layout,
      value: Stage(creating: creating, isFolded: isFolded, problem: problem)
    )
  }

  private func isTyping(_ input: Input) -> Binding<Bool> {
    Binding {
      typing == input
    } set: { isFocused in
      if isFocused { typing = input } else if typing == input { typing = nil }
    }
  }

  private func move(to input: Input?) {
    // Whichever field is next takes the keyboard over itself. Dropped first, it would close.
    switch input {
    case .phone: isTypingPhone = true
    case nil:
      isTypingPhone = false
      typing = nil
    default: typing = input
    }
  }

  private func go() {
    guard !busy else { return }
    if let missing { move(to: missing) } else { Task { await submit() } }
  }

  private func switchMode() {
    move(to: nil)
    creating.toggle()
    problem = nil
  }

  private func clearRefusal() {
    if passwordProblem != nil, !busy { problem = nil }
  }

  /// At the largest text sizes the button and the field don't fit above the
  /// keyboard together, and the field is the one being typed in.
  private func showSubmitWhileTyping(_ proxy: ScrollViewProxy) {
    if creating, !typeSize.isAccessibilitySize { showSubmit(proxy) }
  }

  private func showSubmit(_ proxy: ScrollViewProxy) {
    withAnimation(reduceMotion ? nil : Motion.layout) { proxy.scrollTo(Self.submitButton, anchor: .bottom) }
  }

  private func submit() async {
    guard !busy, missing == nil else { return }
    busy = true
    problem = nil
    let tried = (email, password)
    do {
      if creating {
        var number: String?
        if !DialCode.digits(phone).isEmpty {
          number = country.number(phone)
          guard number != nil else { return fail(DialCode.refusal) }
        }
        try await app.signUp(
          email: email, password: password, name: name.trimmingCharacters(in: .whitespaces), phone: number)
      } else {
        try await app.signIn(email: email, password: password)
      }
    } catch is URLError {
      fail("Can’t connect to Memory Dump. Check your connection and try again.")
    } catch APIError.wrongCredentials where tried != (email, password) {
      // Already corrected while the answer was on its way.
      busy = false
    } catch APIError.wrongCredentials {
      if !reduceMotion { refusals += 1 }
      fail(APIError.wrongCredentials.localizedDescription, isPassword: true)
    } catch APIError.accountCreated {
      creating = false
      fail(APIError.accountCreated.localizedDescription)
    } catch {
      fail(error.localizedDescription)
    }
  }

  private func fail(_ message: String, isPassword: Bool = false) {
    busy = false
    problem = Problem(message: message, isPassword: isPassword)
    Haptics.error()
    AccessibilityNotification.Announcement(message).post()
  }
}

private struct SignInHeading: View {
  let creating: Bool
  let isSmall: Bool
  @Environment(\.dynamicTypeSize) private var typeSize
  @ScaledMetric(relativeTo: .largeTitle) private var height: CGFloat = 66

  var body: some View {
    ZStack(alignment: .topLeading) {
      VStack(alignment: .leading, spacing: 2) {
        Text(creating ? "Create your library" : "Memory Dump")
          .font(.display(36, .heavy, relativeTo: .largeTitle))
          .foregroundStyle(Palette.ink)
          .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
          .minimumScaleFactor(0.75)
          .accessibilityAddTraits(.isHeader)
        Text(creating ? "Save links, videos and notes. Find them again." : "Everything you saved, in one library.")
          .font(.body)
          .foregroundStyle(Palette.ink2)
          .lineLimit(typeSize > .large ? nil : 1)
          .minimumScaleFactor(0.85)
      }
      .id(creating)
      .transition(.words)
    }
    .frame(maxWidth: .infinity, alignment: .topLeading)
    .geometryGroup()
    .scaleEffect(isSmall ? 0.84 : 1, anchor: .topLeading)
    .padding(.bottom, isSmall ? height * -0.16 : 0)
  }
}

private struct FormField<Content: View>: View {
  let label: String
  var isFocused = false
  var isRefused = false
  var hidesLabel = true
  var room: CGFloat = 0
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(label).font(.caption).foregroundStyle(Palette.ink3).accessibilityHidden(hidesLabel)
      content.font(.body)
    }
    .padding(EdgeInsets(top: 9, leading: 16, bottom: 10, trailing: 16 + room))
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Palette.card, in: .rect(cornerRadius: 14))
    .overlay {
      RoundedRectangle(cornerRadius: 14)
        .strokeBorder(
          isRefused ? Palette.failed : isFocused ? Palette.accent : Palette.hairlineStrong,
          lineWidth: isRefused || isFocused ? 2 : 1
        )
        .allowsHitTesting(false)
    }
    .contentShape(.rect(cornerRadius: 14))
    // A label that changes its words stays in the field while the field moves.
    .geometryGroup()
  }
}

private struct PasswordField: View {
  @Binding var password: String
  @Binding var isFocused: Bool
  let isActive: Bool
  let creating: Bool
  let isRefused: Bool
  let onGo: () -> Void
  @State private var isShown = false

  private var label: String { creating ? "Password (10 or more characters)" : "Password" }

  var body: some View {
    FormField(label: label, isFocused: isActive, isRefused: isRefused, room: 32) {
      FormInput(
        purpose: .password(isNew: creating, isShown: isShown), label: label,
        prompt: creating ? "Choose a password" : "Your password", text: $password, isFocused: $isFocused, onReturn: onGo)
    }
    .onTapGesture { isFocused = true }
    .overlay(alignment: .trailing) {
      Button(isShown ? "Hide password" : "Show password", systemImage: isShown ? "eye.slash" : "eye") {
        isShown.toggle()
      }
      .labelStyle(.iconOnly)
      .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
      .foregroundStyle(Palette.ink2)
      .frame(width: 44, height: 44)
      .contentShape(.rect)
      .padding(.trailing, 6)
    }
  }
}

private struct SubmitButton: View {
  let creating: Bool
  let isBusy: Bool
  let isReady: Bool
  let action: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var title: String { creating ? "Create account" : "Sign in" }
  private var busyTitle: String { creating ? "Creating account…" : "Signing in…" }

  var body: some View {
    Button(action: action) {
      ZStack {
        if isBusy, !reduceMotion {
          TurningSpark().transition(
            .asymmetric(
              insertion: .opacity.animation(.easeOut(duration: 0.12).delay(0.03)),
              removal: .opacity.animation(.easeIn(duration: 0.16))))
        } else {
          let words = isBusy ? busyTitle : title
          Text(words).id(words).transition(.words)
        }
      }
      .animation(.easeOut(duration: 0.15), value: isBusy)
      .font(.headline)
      .multilineTextAlignment(.center)
      .padding(.horizontal, 16)
      .padding(.vertical, 8)
      .frame(maxWidth: .infinity, minHeight: 52)
      .geometryGroup()
    }
    .buttonStyle(SubmitStyle(isReady: isReady || isBusy))
    .disabled(!isReady || isBusy)
    .accessibilityLabel(isBusy ? busyTitle : title)
  }
}

private struct SubmitStyle: ButtonStyle {
  let isReady: Bool

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(isReady ? Palette.onInk : Palette.ink2)
      .background(isReady ? Palette.ink : Palette.ink.opacity(0.12), in: .rect(cornerRadius: 26))
      .contentShape(.rect(cornerRadius: 26))
      .opacity(configuration.isPressed ? 0.8 : 1)
      .animation(.easeOut(duration: 0.18), value: isReady)
  }
}

private struct TurningSpark: View {
  var body: some View {
    Spark()
      .frame(width: 26, height: 26)
      .keyframeAnimator(initialValue: 0.0, repeating: true) { spark, angle in
        spark.rotationEffect(.degrees(angle))
      } keyframes: { _ in
        // A quarter turn looks like the start again, so the loop has no seam.
        KeyframeTrack {
          LinearKeyframe(
            90, duration: 0.7,
            timingCurve: .bezier(startControlPoint: UnitPoint(x: 0.6, y: 0), endControlPoint: UnitPoint(x: 0.3, y: 1)))
        }
      }
  }
}

private struct Agreement: View {
  private static let text: AttributedString = {
    var terms = AttributedString("Terms of Use")
    terms.link = PublicPage.terms
    var privacy = AttributedString("Privacy Policy")
    privacy.link = PublicPage.privacy
    var text = AttributedString("By creating an account, you agree to the ")
    text.append(terms)
    text.append(AttributedString(" and "))
    text.append(privacy)
    text.append(AttributedString("."))
    return text
  }()

  var body: some View {
    Text(Self.text)
      .font(.footnote)
      .foregroundStyle(Palette.ink2)
      .tint(Palette.accent)
      .multilineTextAlignment(.center)
      .frame(maxWidth: .infinity)
  }
}

private struct ModeSwitch: View {
  let creating: Bool
  let action: () -> Void

  var body: some View {
    ZStack {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 4) { parts }
        VStack(spacing: 0) { parts }
      }
      .id(creating)
      .transition(.words)
    }
    .font(.subheadline)
    .multilineTextAlignment(.center)
    .frame(maxWidth: .infinity, minHeight: 44)
    .geometryGroup()
  }

  @ViewBuilder private var parts: some View {
    Text(creating ? "Already have an account?" : "New to Memory Dump?").foregroundStyle(Palette.ink2)
    Button(action: action) {
      Text(creating ? "Sign in" : "Create an account")
        .fontWeight(.semibold)
        .foregroundStyle(Palette.accent)
        .frame(minHeight: 44)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
  }
}

/// Makes room first and shows its row once there is some, so rows never cross.
private struct Drawer<Content: View>: View {
  let isOpen: Bool
  var wait = 0.17
  @ViewBuilder let content: Content
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(spacing: 0) {
      if isOpen {
        content
          .fixedSize(horizontal: false, vertical: true)
          .transition(
            .asymmetric(
              insertion: .opacity.animation(.easeOut(duration: 0.13).delay(reduceMotion ? 0 : wait)),
              removal: .opacity.animation(.easeOut(duration: 0.06))))
      }
    }
    .frame(maxWidth: .infinity, alignment: .top)
    .clipped()
    .geometryGroup()
  }
}

extension AnyTransition {
  /// The old words leave before the new ones arrive.
  fileprivate static var words: AnyTransition {
    .asymmetric(
      insertion: .opacity.animation(.easeOut(duration: 0.15).delay(0.08)),
      removal: .opacity.animation(.easeIn(duration: 0.08)))
  }
}

private struct Shake: ViewModifier {
  let count: Int

  func body(content: Content) -> some View {
    content.keyframeAnimator(initialValue: CGFloat.zero, trigger: count) { field, x in
      field.offset(x: x)
    } keyframes: { _ in
      KeyframeTrack {
        for x in [-9, 8, -6, 4, -2, 0] as [CGFloat] { CubicKeyframe(x, duration: 0.063) }
      }
    }
  }
}
