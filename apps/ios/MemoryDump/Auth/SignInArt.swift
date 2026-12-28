import SwiftUI

/// The app icon's brackets: full of saves on sign in, closed around the spark
/// on sign up, and folded to a small logo while someone types.
struct SignInArt: View {
  enum Pose {
    case icon, open, closed, folded
  }

  let pose: Pose
  let width: CGFloat
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var scale: CGFloat { width / SampleSave.box.width }

  private var box: CGSize {
    switch pose {
    case .icon, .open: CGSize(width: width, height: SampleSave.box.height * scale)
    case .closed: Self.icon
    case .folded: CGSize(width: 66, height: 36)
    }
  }

  static let icon = CGSize(width: 150, height: 95)
  static let spark: CGFloat = 56

  private var sparkScale: CGFloat {
    switch pose {
    case .icon, .closed: 1
    case .folded: 0.44
    case .open: 0.01
    }
  }

  var body: some View {
    let brackets = pose == .icon ? Self.icon : box
    let line = pose == .open ? scale : pose == .folded ? 0.5 : 1
    let hasSpark = pose != .open
    ZStack {
      Brackets(stroke: 7 * line, gap: pose == .folded ? 9 : 20 * line, arm: pose == .folded ? 7 : 17 * line)
        .fill(Palette.ink)
        .frame(width: brackets.width, height: brackets.height)
      Spark()
        .fill(Palette.accent)
        .frame(width: Self.spark, height: Self.spark)
        .animation(reduceMotion ? nil : hasSpark ? Motion.open.delay(0.09) : Motion.snap) {
          $0.scaleEffect(sparkScale).rotationEffect(.degrees(hasSpark ? 0 : 90))
        }
        .animation(.easeOut(duration: 0.18)) { $0.opacity(hasSpark ? 1 : 0) }
      SampleSaves(isShown: pose == .open, scale: scale)
    }
    .frame(width: box.width, height: box.height)
    .dynamicTypeSize(.large)
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

enum Motion {
  static let layout = Animation.spring(duration: 0.45, bounce: 0.12)
  /// For Reduce Motion: everything is in place at once, and the fades still run.
  static let still = Animation.linear(duration: 0.001)
  static let open = Animation.spring(duration: 0.32, bounce: 0.1)
  static let land = Animation.spring(duration: 0.3, bounce: 0.25)
  static let gather = Animation.spring(duration: 0.22, bounce: 0)
  static let snap = Animation.spring(duration: 0.3, bounce: 0)
}

private enum SampleSave: CaseIterable {
  case video, reel, post, note

  static let box = CGSize(width: 354, height: 246)

  var frame: CGRect {
    switch self {
    case .video: CGRect(x: 38, y: 4, width: 152, height: 146)
    case .reel: CGRect(x: 172, y: 3, width: 146, height: 158)
    case .post: CGRect(x: 40, y: 153, width: 150, height: 90)
    case .note: CGRect(x: 186, y: 159, width: 134, height: 86)
    }
  }

  var tilt: Double {
    switch self {
    case .video: -4
    case .reel: 4
    case .post: 3
    case .note: -3
    }
  }

  var dropDelay: Double {
    switch self {
    case .note: 0.15
    case .post: 0.175
    case .video: 0.2
    case .reel: 0.225
    }
  }

  // The right-hand saves leave first, or the closing bracket passes over them.
  var gatherDelay: Double { self == .note || self == .reel ? 0 : 0.025 }
}

/// Hangs off a single point at the middle of the brackets, so the saves gather
/// there wherever the brackets are heading.
private struct SampleSaves: View {
  let isShown: Bool
  let scale: CGFloat
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    ZStack(alignment: .topLeading) {
      ForEach(SampleSave.allCases, id: \.self) { save in
        ZStack(alignment: .topLeading) {
          if isShown {
            SampleSaveCard(save: save)
              .rotationEffect(.degrees(save.tilt))
              .transition(transition(of: save))
          }
        }
        .frame(width: save.frame.width, height: save.frame.height, alignment: .topLeading)
        .offset(x: save.frame.minX - SampleSave.box.width / 2, y: save.frame.minY - SampleSave.box.height / 2)
      }
    }
    .frame(width: 0, height: 0, alignment: .topLeading)
    .scaleEffect(scale)
    .geometryGroup()
  }

  private func transition(of save: SampleSave) -> AnyTransition {
    // Fading out, the saves would hang over the heading that has already moved up.
    guard !reduceMotion else {
      return .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.2)), removal: .identity)
    }
    return .asymmetric(
      insertion: AnyTransition(DropAndGather(save: save)).animation(Motion.land.delay(save.dropDelay)),
      removal: AnyTransition(DropAndGather(save: save)).animation(Motion.gather.delay(save.gatherDelay)))
  }
}

/// Changes nothing at rest, because an asymmetric transition applies both of its
/// halves there and the change would count twice.
private struct DropAndGather: Transition {
  let save: SampleSave

  func body(content: Content, phase: TransitionPhase) -> some View {
    content
      .scaleEffect(phase == .didDisappear ? 0.12 : 1)
      .rotationEffect(.degrees(tilt(phase)))
      .offset(offset(phase))
      .animation(fade(phase)) { $0.opacity(phase.isIdentity ? 1 : 0) }
  }

  private func tilt(_ phase: TransitionPhase) -> Double {
    switch phase {
    case .willAppear: save.tilt * -2.6
    case .identity: 0
    case .didDisappear: -save.tilt
    }
  }

  private func offset(_ phase: TransitionPhase) -> CGSize {
    switch phase {
    case .willAppear: CGSize(width: 0, height: -48)
    case .identity: .zero
    case .didDisappear:
      CGSize(width: SampleSave.box.width / 2 - save.frame.midX, height: SampleSave.box.height / 2 - save.frame.midY)
    }
  }

  private func fade(_ phase: TransitionPhase) -> Animation {
    phase == .didDisappear
      ? .easeIn(duration: 0.11).delay(0.07 + save.gatherDelay) : .linear(duration: 0.11).delay(save.dropDelay)
  }
}

private struct SampleSaveCard: View {
  let save: SampleSave

  var body: some View {
    content
      .frame(width: save.frame.width, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
      .background(fill)
      .clipShape(.rect(cornerRadius: 22))
      .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(Palette.postEdge) }
      .shadow(color: Palette.shadow(0.12), radius: 12, y: 10)
  }

  @ViewBuilder private var content: some View {
    switch save {
    case .video:
      VStack(alignment: .leading, spacing: 0) {
        picture(height: 56).background(.white.opacity(0.18))
        words("How espresso really works", on: .youtube)
      }
    case .reel:
      VStack(alignment: .leading, spacing: 0) {
        picture(height: 62)
          .background(.white.opacity(0.22), in: .rect(cornerRadius: 16))
          .padding([.horizontal, .top], 8)
        words("One-pan gnocchi", on: .instagram)
      }
    case .post:
      VStack(alignment: .leading, spacing: 7) {
        SiteLine(platform: .reddit, text: Platform.reddit.name)
        title("Ten days in Japan").foregroundStyle(.white)
      }
      .padding(EdgeInsets(top: 12, leading: 13, bottom: 14, trailing: 13))
    case .note:
      VStack(alignment: .leading, spacing: 6) {
        title("Books to read next").foregroundStyle(Palette.onPastel)
        Text("Note").font(.caption).foregroundStyle(Swatch.mint.ink)
      }
      .padding(EdgeInsets(top: 12, leading: 13, bottom: 14, trailing: 13))
    }
  }

  private var fill: AnyShapeStyle {
    switch save {
    case .video: Platform.youtube.surface
    case .reel:
      AnyShapeStyle(
        LinearGradient(
          stops: [
            .init(color: Color(hex: 0xFA7E1E), location: 0), .init(color: Color(hex: 0xD62976), location: 0.45),
            .init(color: Color(hex: 0x8134AF), location: 1),
          ], startPoint: .top, endPoint: .bottom))
    case .post: Platform.reddit.surface
    case .note: AnyShapeStyle(Swatch.mint.fill)
    }
  }

  private func picture(height: CGFloat) -> some View {
    Image(systemName: "play.fill")
      .font(.system(size: 17))
      .foregroundStyle(.white.opacity(0.9))
      .frame(maxWidth: .infinity)
      .frame(height: height)
  }

  private func words(_ text: String, on platform: Platform) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      title(text).foregroundStyle(.white)
      SiteLine(platform: platform, text: platform.name)
    }
    .padding(EdgeInsets(top: 12, leading: 13, bottom: 14, trailing: 13))
  }

  private func title(_ text: String) -> Text { Text(text).font(.cardTitle) }
}

/// The icon opening over Home after a sign-in. The app is already there
/// underneath, and takes the taps.
struct IconOpening: View {
  let onFinish: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var isShown = false
  @State private var isOpen = false
  @State private var isGone = false

  var body: some View {
    GeometryReader { screen in
      ZStack {
        Brackets()
          .fill(Palette.ink)
          .frame(
            width: isOpen ? screen.size.width + 38 : SignInArt.icon.width,
            height: isOpen ? screen.size.height - 94 : SignInArt.icon.height)
        Spark()
          .fill(Palette.accent)
          .frame(width: SignInArt.spark, height: SignInArt.spark)
          .animation(.easeIn(duration: 0.2).delay(0.1)) {
            $0.scaleEffect(isOpen ? 0.01 : 1).rotationEffect(.degrees(isOpen ? 90 : 0))
          }
      }
      .opacity(isShown ? 1 : 0)
      .opacity(isGone ? 0 : 1)
      .frame(width: screen.size.width, height: screen.size.height)
    }
    .ignoresSafeArea()
    .allowsHitTesting(false)
    .accessibilityHidden(true)
    .onAppear(perform: open)
  }

  private func open() {
    guard !reduceMotion else {
      onFinish()
      return
    }
    withAnimation(.linear(duration: 0.06).delay(0.06)) { isShown = true }
    withAnimation(.timingCurve(0.5, 0, 0.25, 1, duration: 0.34).delay(0.06)) { isOpen = true }
    withAnimation(.easeIn(duration: 0.13).delay(0.27)) { isGone = true } completion: { onFinish() }
  }
}
